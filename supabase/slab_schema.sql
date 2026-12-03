-- ============================================================
-- Slab: Richest Base board. Run AFTER schema.sql. Safe to re-run. Then: notify pgrst, 'reload schema';
--
-- Slab posts one entry per account: the worth of what is built, the worth of what is stored (Chits, the same
-- worth raids use) and a small JPEG photo of the base (base64, at most ~200 KB). A new post replaces the old one.
-- TODO: the server trusts the game's numbers for now (capped); recompute them from the uploaded base save later.
-- ============================================================

create table if not exists public.slab_bases (
  player_id    uuid primary key references public.players (player_id) on delete cascade,
  built_value  bigint not null default 0,
  stored_value bigint not null default 0,
  image        text not null default '',
  hidden       boolean not null default false,
  updated_at   timestamptz not null default now()
);
create index if not exists slab_bases_value_index on public.slab_bases ((built_value + stored_value) desc);

alter table public.slab_bases enable row level security;
revoke all on public.slab_bases from anon, authenticated;

-- Posts (or replaces) this player's base. Errors: invalid_image, too_soon.
create or replace function public.submit_slab_base(p_player_key text, p_built_value bigint, p_stored_value bigint, p_image text)
returns json
language plpgsql volatile security definer set search_path = ''
as $$
declare
  v_player_id uuid := private.require_player(p_player_key);
  -- TUNING: one post per player this often; the biggest photo accepted; a sanity cap on reported worth.
  v_min_gap constant interval := interval '60 seconds';
  v_max_image_chars constant integer := 280000;
  v_max_value constant bigint := 100000000;
  v_last timestamptz;
begin
  -- A JPEG in base64 starts with /9j/ and holds only base64 characters, so it can never be HTML or script.
  if p_image is null or char_length(p_image) > v_max_image_chars or left(p_image, 4) <> '/9j/' or p_image !~ '^[A-Za-z0-9+/]+={0,2}$' then
    raise exception 'invalid_image';
  end if;
  select updated_at into v_last from public.slab_bases where player_id = v_player_id;
  if v_last is not null and v_last > now() - v_min_gap then
    raise exception 'too_soon';
  end if;
  insert into public.slab_bases (player_id, built_value, stored_value, image, updated_at)
  values (v_player_id, least(greatest(coalesce(p_built_value, 0), 0), v_max_value), least(greatest(coalesce(p_stored_value, 0), 0), v_max_value), p_image, now())
  on conflict (player_id) do update
    set built_value = excluded.built_value, stored_value = excluded.stored_value, image = excluded.image, updated_at = excluded.updated_at;
  return json_build_object('ok', true, 'rank', (
    select count(*) + 1 from public.slab_bases
     where not hidden and built_value + stored_value > least(greatest(coalesce(p_built_value, 0), 0), v_max_value) + least(greatest(coalesce(p_stored_value, 0), 0), v_max_value)));
end;
$$;

-- The richest bases, photo included. Returns {"entries":[{"rank","playerId","displayName","builtValue","storedValue","value","image","updatedAt"}]}
create or replace function public.get_slab_bases(p_limit integer default 10)
returns json
language sql stable security definer set search_path = ''
as $$
  select json_build_object('entries', coalesce(json_agg(entry order by entry.rank), '[]'::json))
    from (
      select row_number() over (order by b.built_value + b.stored_value desc, b.updated_at) as rank,
             b.player_id as "playerId", p.display_name as "displayName",
             b.built_value as "builtValue", b.stored_value as "storedValue", b.built_value + b.stored_value as value,
             b.image, b.updated_at as "updatedAt"
        from public.slab_bases b join public.players p on p.player_id = b.player_id
       where not b.hidden
       order by b.built_value + b.stored_value desc, b.updated_at
       limit least(greatest(coalesce(p_limit, 10), 1), 25)
    ) entry;
$$;

grant execute on function public.submit_slab_base(text, bigint, bigint, text) to anon, authenticated;
grant execute on function public.get_slab_bases(integer) to anon, authenticated;
