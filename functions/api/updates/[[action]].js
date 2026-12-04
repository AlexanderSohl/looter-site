// SLAB server updates: the admin page uploads a package here, the game server downloads it. A Cloudflare Pages Function with an R2 bucket
// bound as SERVER_UPDATES (Pages project -> Settings -> Bindings). Packages are signed on the owner's PC and the server refuses any other,
// so this only stores and hands out files.
//
//   GET    /api/updates                      (admin)  the packages kept
//   POST   /api/updates/start                (admin)  {protocol, built, size} -> {id, uploadId, partSize}
//   PUT    /api/updates/part?id&uploadId&n   (admin)  one piece of the file -> {partNumber, etag}
//   POST   /api/updates/finish               (admin)  {id, uploadId, parts}
//   DELETE /api/updates?id                   (admin)
//   GET    /api/updates/file?id                       the file itself; the unguessable id is the permission
//
// Admins are the website's own: the login token goes in the X-Player-Key header and is checked with admin_overview.

// Same public values as public/config.js.
const SUPABASE_URL = 'https://ijvkketzfugbsfactzrq.supabase.co';
const SUPABASE_KEY = 'sb_publishable_CxqqJr8cQToZKxeft6v5PQ_1RQD_SD5';
const PREFIX = 'server-updates/';
const PART_SIZE = 20 * 1024 * 1024;
const LARGEST_PACKAGE = 600 * 1024 * 1024;
const KEPT_PACKAGES = 3;
const ID_PATTERN = /^[0-9a-f]{32}$/;

function reply(data, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
}

function refuse(error, status) {
  return reply({ error }, status);
}

// Null when the caller is an admin, otherwise the answer to send.
async function checkAdmin(request) {
  const key = request.headers.get('X-Player-Key') || '';
  if (!key || key.length > 200) { return refuse('invalid_key', 401); }
  let response;
  try {
    response = await fetch(SUPABASE_URL + '/rest/v1/rpc/admin_overview', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', apikey: SUPABASE_KEY },
      body: JSON.stringify({ p_player_key: key })
    });
  } catch (e) {
    return refuse('network', 502);
  }
  if (response.ok) { return null; }
  let message = '';
  try { message = (await response.json()).message || ''; } catch (e) { /* not JSON */ }
  if (message === 'invalid_key') { return refuse('invalid_key', 401); }
  if (message === 'not_admin') { return refuse('not_admin', 403); }
  return refuse('network', 502);
}

function newId() {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (b) => b.toString(16).padStart(2, '0')).join('');
}

async function listPackages(bucket) {
  const listed = await bucket.list({ prefix: PREFIX, include: ['customMetadata'] });
  return listed.objects.map((object) => ({
    id: object.key.slice(PREFIX.length),
    size: object.size,
    uploaded: object.uploaded,
    protocol: Number((object.customMetadata || {}).protocol || 0),
    built: Number((object.customMetadata || {}).built || 0)
  })).sort((a, b) => new Date(b.uploaded) - new Date(a.uploaded));
}

async function sendFile(bucket, url) {
  const id = url.searchParams.get('id') || '';
  const object = ID_PATTERN.test(id) ? await bucket.get(PREFIX + id) : null;
  if (!object) { return refuse('no_such_package', 404); }
  return new Response(object.body, {
    headers: { 'Content-Type': 'application/x-tar', 'Content-Length': String(object.size), 'Cache-Control': 'no-store' }
  });
}

async function startUpload(bucket, request) {
  const asked = await request.json();
  const protocol = Number(asked.protocol);
  const built = Number(asked.built);
  const size = Number(asked.size);
  if (!Number.isInteger(protocol) || protocol <= 0 || !Number.isInteger(built) || built <= 0) { return refuse('bad_package', 400); }
  if (!(size > 0) || size > LARGEST_PACKAGE) { return refuse('too_large', 413); }
  const id = newId();
  const upload = await bucket.createMultipartUpload(PREFIX + id, { customMetadata: { protocol: String(protocol), built: String(built) } });
  return reply({ id, uploadId: upload.uploadId, partSize: PART_SIZE });
}

async function uploadPart(bucket, request, url) {
  const id = url.searchParams.get('id') || '';
  const uploadId = url.searchParams.get('uploadId') || '';
  const number = Number(url.searchParams.get('n'));
  const length = Number(request.headers.get('Content-Length') || 0);
  if (!ID_PATTERN.test(id) || !uploadId || !Number.isInteger(number) || number < 1 || number > Math.ceil(LARGEST_PACKAGE / PART_SIZE)) {
    return refuse('bad_request', 400);
  }
  if (length > PART_SIZE) { return refuse('too_large', 413); }
  const part = await bucket.resumeMultipartUpload(PREFIX + id, uploadId).uploadPart(number, request.body);
  return reply({ partNumber: part.partNumber, etag: part.etag });
}

async function finishUpload(bucket, request) {
  const asked = await request.json();
  if (!ID_PATTERN.test(asked.id || '') || !asked.uploadId || !Array.isArray(asked.parts)) { return refuse('bad_request', 400); }
  await bucket.resumeMultipartUpload(PREFIX + asked.id, asked.uploadId).complete(asked.parts);
  // Only the newest few are kept, to stay inside the free storage.
  const old = (await listPackages(bucket)).filter((p) => p.id !== asked.id).slice(KEPT_PACKAGES - 1);
  for (const gone of old) { await bucket.delete(PREFIX + gone.id); }
  return reply({ ok: true, id: asked.id });
}

export async function onRequest(context) {
  const { request, env, params } = context;
  const bucket = env.SERVER_UPDATES;
  const url = new URL(request.url);
  const action = (params.action || []).join('/');
  const method = request.method;
  if (!bucket) { return refuse('storage_not_set_up', 503); }
  try {
    if (action === 'file' && method === 'GET') { return await sendFile(bucket, url); }
    const refusal = await checkAdmin(request);
    if (refusal) { return refusal; }
    if (action === '' && method === 'GET') { return reply({ packages: await listPackages(bucket) }); }
    if (action === '' && method === 'DELETE') {
      const id = url.searchParams.get('id') || '';
      if (!ID_PATTERN.test(id)) { return refuse('bad_request', 400); }
      await bucket.delete(PREFIX + id);
      return reply({ ok: true });
    }
    if (action === 'start' && method === 'POST') { return await startUpload(bucket, request); }
    if (action === 'part' && method === 'PUT') { return await uploadPart(bucket, request, url); }
    if (action === 'finish' && method === 'POST') { return await finishUpload(bucket, request); }
    return refuse('not_found', 404);
  } catch (e) {
    return refuse('storage_error', 500);
  }
}
