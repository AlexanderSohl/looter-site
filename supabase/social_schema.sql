-- ============================================================
-- Friends + presence for every game on the site (Slab first). Run AFTER schema.sql.
--
-- Paste this whole file into Supabase -> SQL Editor -> Run. Safe to re-run (it never deletes data).
-- Then run:  notify pgrst, 'reload schema';
--
-- How it works:
--   * Friends are between accounts (public.players). A request is one row (requester -> addressee, 'pending');
--     accepting turns it 'accepted'. Asking someone who already asked you accepts straight away.
--   * A game sends its presence (which game, what the player is doing, the code of the server they are on)
--     when it changes and every ~15 s. A player is ONLINE while their presence is under 45 s old.
--     The join code is only ever shown to accepted friends.
--   * Join proofs: a game host has to know that a joining player really is the account they say. The joiner
--     asks for a one-time proof (issue_join_proof) and sends it to the host only; the host redeems it
--     (redeem_join_proof) and gets the account back. Proofs last 2 minutes and work once.
--   * Like schema.sql: tables are locked, only these functions are callable with the public key.
-- ============================================================

-- ---------- Tables ----------

create table if not exists public.friendships (
  requester_id uuid not null references public.players (player_id) on delete cascade,
  addressee_id uuid not null references public.players (player_id) on delete cascade,
  status       text not null default 'pending' check (status in ('pending', 'accepted')),
  created_at   timestamptz not null default now(),
  primary key (requester_id, addressee_id),
  check (requester_id <> addressee_id)
);
create index if not exists friendships_addressee_index on public.friendships (addressee_id);

create table if not exists public.presence (
  player_id  uuid primary key references public.players (player_id) on delete cascade,
  game       text not null default '',
  status     text not null default '',
  join_code  text not null default '',
  last_seen  timestamptz not null default now()
);

create table if not exists private.join_proofs (
  proof_hash bytea primary key,
  player_id  uuid not null references public.players (player_id) on delete cascade,
  expires_at timestamptz not null
);

alter table public.friendships enable row level security;
alter table public.presence enable row level security;
alter table private.join_proofs enable row level security;
revoke all on public.friendships, public.presence from anon, authenticated;
revoke all on private.join_proofs from anon, authenticated;

-- ---------- Helpers (not callable from the API) ----------

-- TUNING: how long presence counts as online, and the limits on friends and open requests.
create or replace function private.presence_online_seconds() returns integer language sql immutable set search_path = '' as $$ select 45 $$;
create or replace function private.max_friends() returns integer language sql immutable set search_path = '' as $$ select 200 $$;
create or replace function private.max_open_requests() returns integer language sql immutable set search_path = '' as $$ select 30 $$;

-- The friendship row between two players in either direction (null when none).
create or replace function private.find_friendship(p_first uuid, p_second uuid)
returns public.friendships
language sql stable set search_path = ''
as $$
  select * from public.friendships
   where (requester_id = p_first and addressee_id = p_second)
      or (requester_id = p_second and addressee_id = p_first)
   limit 1;
$$;

-- ---------- Public API (RPC) ----------

-- Friends, requests to you and requests from you, with friends' presence.
-- Returns {"friends":[{"playerId","displayName","standing":"friend|incoming|outgoing","online","game","status","joinCode"}]}
create or replace function public.get_friends(p_player_key text)
returns json
language plpgsql stable security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
  v_online_after timestamptz := now() - make_interval(secs => private.presence_online_seconds());
begin
  return json_build_object('friends', coalesce((
    select json_agg(row_to_json(entry) order by entry.sort_order, lower(entry."displayName"))
      from (
        select other.player_id as "playerId",
               other.display_name as "displayName",
               case when f.status = 'accepted' then 'friend'
                    when f.addressee_id = v_player_id then 'incoming'
                    else 'outgoing' end as standing,
               (f.status = 'accepted' and coalesce(p.last_seen > v_online_after, false)) as online,
               case when f.status = 'accepted' and p.last_seen > v_online_after then p.game else '' end as game,
               case when f.status = 'accepted' and p.last_seen > v_online_after then p.status else '' end as status,
               case when f.status = 'accepted' and p.last_seen > v_online_after then p.join_code else '' end as "joinCode",
               -- Requests first, then friends online, then the rest.
               case when f.status = 'pending' and f.addressee_id = v_player_id then 0
                    when f.status = 'accepted' and p.last_seen > v_online_after then 1
                    when f.status = 'accepted' then 2
                    else 3 end as sort_order
          from public.friendships f
          join public.players other
            on other.player_id = case when f.requester_id = v_player_id then f.addressee_id else f.requester_id end
          left join public.presence p on p.player_id = other.player_id
         where f.requester_id = v_player_id or f.addressee_id = v_player_id
      ) entry
  ), '[]'::json));
end;
$$;

-- Sends a friend request by account name. Asking someone who already asked you makes you friends.
-- Returns {"ok":true,"accepted":bool}. Errors: no_such_player, cannot_add_self, already_friends, already_requested, too_many_requests, too_many_friends.
create or replace function public.send_friend_request(p_player_key text, p_friend_name text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
  v_other_id uuid;
  v_existing public.friendships;
begin
  select player_id into v_other_id from public.players where lower(display_name) = lower(private.clean_name(p_friend_name));
  if v_other_id is null then
    raise exception 'no_such_player';
  end if;
  if v_other_id = v_player_id then
    raise exception 'cannot_add_self';
  end if;
  v_existing := private.find_friendship(v_player_id, v_other_id);
  if v_existing.requester_id is not null then
    if v_existing.status = 'accepted' then
      raise exception 'already_friends';
    end if;
    if v_existing.requester_id = v_player_id then
      raise exception 'already_requested';
    end if;
    -- They asked first: this is a yes.
    update public.friendships set status = 'accepted' where requester_id = v_other_id and addressee_id = v_player_id;
    return json_build_object('ok', true, 'accepted', true);
  end if;
  if (select count(*) from public.friendships where requester_id = v_player_id and status = 'pending') >= private.max_open_requests() then
    raise exception 'too_many_requests';
  end if;
  if (select count(*) from public.friendships where (requester_id = v_player_id or addressee_id = v_player_id) and status = 'accepted') >= private.max_friends() then
    raise exception 'too_many_friends';
  end if;
  insert into public.friendships (requester_id, addressee_id) values (v_player_id, v_other_id);
  return json_build_object('ok', true, 'accepted', false);
end;
$$;

-- Accepts or declines a request someone sent you. Errors: no_such_request, too_many_friends.
create or replace function public.respond_friend_request(p_player_key text, p_other_id uuid, p_accept boolean)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
begin
  if not exists (select 1 from public.friendships where requester_id = p_other_id and addressee_id = v_player_id and status = 'pending') then
    raise exception 'no_such_request';
  end if;
  if not p_accept then
    delete from public.friendships where requester_id = p_other_id and addressee_id = v_player_id;
    return json_build_object('ok', true);
  end if;
  if (select count(*) from public.friendships where (requester_id = v_player_id or addressee_id = v_player_id) and status = 'accepted') >= private.max_friends() then
    raise exception 'too_many_friends';
  end if;
  update public.friendships set status = 'accepted' where requester_id = p_other_id and addressee_id = v_player_id;
  return json_build_object('ok', true);
end;
$$;

-- Removes a friend, or cancels a request you sent (whichever exists).
create or replace function public.remove_friend(p_player_key text, p_other_id uuid)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
begin
  delete from public.friendships
   where (requester_id = v_player_id and addressee_id = p_other_id)
      or (requester_id = p_other_id and addressee_id = v_player_id);
  return json_build_object('ok', true);
end;
$$;

-- What this player is doing right now. Games call it when it changes and every ~15 s as a heartbeat.
create or replace function public.set_presence(p_player_key text, p_game text, p_status text, p_join_code text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
begin
  insert into public.presence (player_id, game, status, join_code, last_seen)
  values (v_player_id, left(coalesce(p_game, ''), 24), left(coalesce(p_status, ''), 80), left(coalesce(p_join_code, ''), 32), now())
  on conflict (player_id) do update
    set game = excluded.game, status = excluded.status, join_code = excluded.join_code, last_seen = excluded.last_seen;
  return json_build_object('ok', true);
end;
$$;

-- Marks this player offline straight away (a game closing).
create or replace function public.clear_presence(p_player_key text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
begin
  delete from public.presence where player_id = v_player_id;
  return json_build_object('ok', true);
end;
$$;

-- A one-time proof of who you are, to hand to a game host. Returns {"proof":"..."}.
create or replace function public.issue_join_proof(p_player_key text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
  v_proof text := encode(extensions.gen_random_bytes(24), 'hex');
begin
  delete from private.join_proofs where expires_at < now();
  -- Keep only a handful per player, so the table cannot be flooded.
  delete from private.join_proofs
   where player_id = v_player_id
     and proof_hash not in (select proof_hash from private.join_proofs where player_id = v_player_id order by expires_at desc limit 4);
  insert into private.join_proofs (proof_hash, player_id, expires_at)
  values (extensions.digest(v_proof, 'sha256'), v_player_id, now() + interval '2 minutes');
  return json_build_object('proof', v_proof);
end;
$$;

-- Used by a game host: who handed me this proof? Works once. Returns {"playerId","displayName"} or {"error":"invalid_proof"}.
create or replace function public.redeem_join_proof(p_proof text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player public.players;
begin
  delete from private.join_proofs where expires_at < now();
  select p.* into v_player
    from private.join_proofs j join public.players p on p.player_id = j.player_id
   where j.proof_hash = extensions.digest(coalesce(p_proof, ''), 'sha256');
  if v_player.player_id is null then
    return json_build_object('error', 'invalid_proof');
  end if;
  delete from private.join_proofs where proof_hash = extensions.digest(p_proof, 'sha256');
  return json_build_object('playerId', v_player.player_id, 'displayName', v_player.display_name);
end;
$$;

grant execute on function public.get_friends(text) to anon, authenticated;
grant execute on function public.send_friend_request(text, text) to anon, authenticated;
grant execute on function public.respond_friend_request(text, uuid, boolean) to anon, authenticated;
grant execute on function public.remove_friend(text, uuid) to anon, authenticated;
grant execute on function public.set_presence(text, text, text, text) to anon, authenticated;
grant execute on function public.clear_presence(text) to anon, authenticated;
grant execute on function public.issue_join_proof(text) to anon, authenticated;
grant execute on function public.redeem_join_proof(text) to anon, authenticated;
