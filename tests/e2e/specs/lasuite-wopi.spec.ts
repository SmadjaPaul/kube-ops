import { test, expect, BrowserContext } from '@playwright/test';
import { createHash, createPrivateKey, KeyObject, sign } from 'node:crypto';
import { existsSync, readFileSync, statSync } from 'node:fs';
import {
  URLs,
  attachClassification,
  maybeAuthenticateAtAuthentik,
  qaCredentials,
  secondaryCredentials,
} from './support';

/**
 * PRD-149: WOPI integration scenarios for the dormant La Suite base. Drive is the
 * WOPI host (CheckFileInfo, GetFile, PutFile), Collabora the WOPI client (the
 * editor). The scenarios only run against an explicitly configured disposable
 * target: without DRIVE_URL and OFFICE_URL they are skipped, never production.
 *
 * Drive only accepts host API calls signed with the Collabora proof key. The
 * unsigned refusals need no key. The signed scenarios play the editor with the
 * key of the disposable target, read from WOPI_PROOF_KEY_FILE; without that file
 * they fail (never skipped for a missing key).
 */

const drive = URLs.drive;
const office = URLs.office;
const keyFile = process.env.WOPI_PROOF_KEY_FILE ?? '';

// The proof key signs as the editor: owner-only file, disposable target only.
function proofKey(): KeyObject {
  expect(new URL(drive).hostname, 'WOPI_PROOF_KEY_TARGET').toMatch(/^[a-z0-9-]+-e2e\./);
  expect(existsSync(keyFile), 'WOPI_PROOF_KEY_FILE required').toBe(true);
  expect(statSync(keyFile).mode & 0o077, 'WOPI_PROOF_KEY_MODE').toBe(0);
  const key = createPrivateKey(readFileSync(keyFile));
  expect(key.asymmetricKeyType, 'WOPI_PROOF_KEY_TYPE').toBe('rsa');
  return key;
}

type Credentials = { username: string; password: string };

async function login(context: BrowserContext, credentials: Credentials) {
  const page = await context.newPage();
  await page.goto(drive, { waitUntil: 'domcontentloaded' });
  const signIn = /sign in|log in|login|sso|oidc|authentik/i;
  const entry = page
    .getByRole('button', { name: signIn })
    .or(page.getByRole('link', { name: signIn }))
    .first();
  if (await entry.isVisible().catch(() => false)) await entry.click();
  await page.waitForLoadState('domcontentloaded');
  await maybeAuthenticateAtAuthentik(page, credentials);
  await page.waitForURL((url) => url.hostname === new URL(drive).hostname, { timeout: 30_000 });
}

// Drive uses Django session authentication: unsafe API calls need the CSRF
// token of the session and an Origin that matches the target.
async function csrfHeaders(context: BrowserContext) {
  const cookie = (await context.cookies(drive)).find((c) => c.name === 'csrftoken');
  expect(cookie?.value, 'WOPI_CSRF_COOKIE').toBeTruthy();
  return { 'X-CSRFToken': cookie!.value, Origin: new URL(drive).origin, Referer: `${drive}/` };
}

// The stored bytes, read the way the browser downloads them (/media/ proxy).
async function download(context: BrowserContext, itemId: string) {
  const item = await context.request.get(`${drive}/api/v1.0/items/${itemId}/`);
  expect(item.status(), 'WOPI_MEDIA_ITEM_READ').toBe(200);
  const { url } = await item.json();
  expect(url, 'WOPI_MEDIA_URL').toContain('/media/');
  // The session cookies must never leave the target.
  expect(new URL(url).origin, 'WOPI_MEDIA_ORIGIN').toBe(new URL(drive).origin);
  const got = await context.request.get(url);
  expect(got.status(), 'WOPI_MEDIA_GET').toBe(200);
  return got.body();
}

// Proof headers of a WOPI request, as built by build_expected_proof in Drive
// v0.25.3 (src/backend/wopi/utils/signature.py): length prefixed token,
// upper-cased URL and .NET ticks (100 ns since year 1), signed RSA-SHA256.
function proofHeaders(key: KeyObject, token: string, url: string) {
  const ticks = Buffer.alloc(8);
  ticks.writeBigUInt64BE(BigInt(Date.now()) * 10_000n + 621_355_968_000_000_000n);
  const fields = [Buffer.from(token), Buffer.from(url.toUpperCase()), ticks];
  const proof = Buffer.concat(
    fields.flatMap((field) => {
      const length = Buffer.alloc(4);
      length.writeUInt32BE(field.length);
      return [length, field];
    }),
  );
  return {
    Authorization: `Bearer ${token}`,
    'X-WOPI-Proof': sign('RSA-SHA256', proof, key).toString('base64'),
    'X-WOPI-TimeStamp': ticks.readBigUInt64BE().toString(),
  };
}

async function uploadProbe(context: BrowserContext) {
  const content = Buffer.from('PRD-149 WOPI probe\n');
  const headers = await csrfHeaders(context);
  const created = await context.request.post(`${drive}/api/v1.0/items/`, {
    headers,
    data: { type: 'file', title: 'wopi-prd149.txt', size: content.length },
  });
  expect(created.status(), 'WOPI_ITEM_CREATED').toBe(201);
  const item = await created.json();
  expect(item.id, 'WOPI_ITEM_ID').toBeTruthy();
  expect(typeof item.policy, 'WOPI_UPLOAD_POLICY').toBe('string');
  // The presigned URL signs the ACL header when Drive sets an upload ACL.
  const signed = new URL(item.policy).searchParams.get('X-Amz-SignedHeaders') ?? '';
  const put = await context.request.put(item.policy, {
    headers: signed.split(';').includes('x-amz-acl') ? { 'x-amz-acl': 'private' } : {},
    data: content,
  });
  expect(put.ok(), 'WOPI_UPLOAD_PUT').toBeTruthy();
  const ended = await context.request.post(`${drive}/api/v1.0/items/${item.id}/upload-ended/`, {
    headers,
  });
  expect(ended.status(), 'WOPI_UPLOAD_ENDED').toBe(200);
  return { id: item.id as string, content };
}

async function wopiToken(context: BrowserContext, itemId: string) {
  const res = await context.request.get(`${drive}/api/v1.0/items/${itemId}/wopi/`);
  expect(res.status(), 'WOPI_SESSION_HTTP').toBe(200);
  const body = await res.json();
  expect(body.access_token, 'WOPI_ACCESS_TOKEN').toBeTruthy();
  return body.access_token as string;
}

test.describe('La Suite WOPI Collabora', () => {
  test.skip(!drive || !office, 'Disposable target not configured (DRIVE_URL, OFFICE_URL)');

  // La classification d'echec reprend l'identifiant du scenario (premier mot du titre).
  test.afterEach(async ({}, testInfo) => {
    if (testInfo.status !== testInfo.expectedStatus) {
      await attachClassification(testInfo, `${testInfo.title.split(' ')[0]}_FAILED`);
    }
  });

  test('WOPI_ADMIN_ENDPOINTS the admin console and the metrics are denied', async ({ context }) => {
    // The WOPI discovery is public: Drive (the WOPI host) reads it to learn where
    // the editor is launched.
    const discovery = await context.request.get(`${office}/hosting/discovery`);
    expect(discovery.status(), 'WOPI_DISCOVERY_HTTP').toBe(200);
    expect(await discovery.text(), 'WOPI_DISCOVERY_EDIT_ACTION').toContain('name="edit"');

    // The admin console and the metrics must not answer without credentials.
    for (const path of ['/cool/adminws', '/cool/getMetrics']) {
      const res = await context.request.get(`${office}${path}`);
      expect(res.ok(), `WOPI_ADMIN_DENIED ${path}`).toBeFalsy();
    }

    // PRD-148: the office route sends the admin paths to a sink service, so
    // valid Collabora admin credentials must not open them through the Gateway.
    const username = process.env.WOPI_ADMIN_USERNAME ?? '';
    const password = process.env.WOPI_ADMIN_PASSWORD ?? '';
    test.skip(!username || !password, 'Collabora admin credentials not provided');
    const basic = Buffer.from(`${username}:${password}`).toString('base64');
    const admin = await context.request.get(`${office}/cool/adminws`, {
      headers: { Authorization: `Basic ${basic}` },
    });
    expect(admin.ok(), 'WOPI_ADMIN_DENIED_WITH_CREDENTIALS').toBeFalsy();
  });

  test('WOPI_UPLOAD a document is uploaded and acknowledged', async ({ context }) => {
    await login(context, qaCredentials());
    const probe = await uploadProbe(context);

    const item = await context.request.get(`${drive}/api/v1.0/items/${probe.id}/`);
    expect(item.status(), 'WOPI_UPLOAD_ITEM_READ').toBe(200);
    const body = await item.json();
    expect(body.upload_state, 'WOPI_UPLOAD_STATE').not.toBe('pending');
    expect(body.size, 'WOPI_UPLOAD_SIZE').toBe(probe.content.length);
  });

  test('WOPI_PROOF_REQUIRED the host API refuses calls without the editor proof', async ({
    context,
  }) => {
    const discovery = await context.request.get(`${office}/hosting/discovery`);
    expect(await discovery.text(), 'WOPI_DISCOVERY_PROOF_KEY').toContain('<proof-key');

    await login(context, qaCredentials());
    const probe = await uploadProbe(context);
    const headers = { Authorization: `Bearer ${await wopiToken(context, probe.id)}` };
    const host = `${drive}/api/v1.0/wopi/files/${probe.id}`;

    // Drive v0.25.3 answers exactly 500 for a missing proof. Any other status
    // fails: a PutFile that skips the proof check would answer 409 to this lock.
    const info = await context.request.get(host, { headers });
    expect(info.status(), 'WOPI_CHECK_FILE_INFO_UNSIGNED').toBe(500);
    const got = await context.request.get(`${host}/contents`, { headers });
    expect(got.status(), 'WOPI_GET_FILE_UNSIGNED').toBe(500);
    const put = await context.request.post(`${host}/contents`, {
      headers: { ...headers, 'X-WOPI-Override': 'PUT', 'X-WOPI-Lock': 'prd149-unsigned' },
      data: Buffer.from('PRD-149 unsigned write\n'),
    });
    expect(put.status(), 'WOPI_PUT_FILE_UNSIGNED').toBe(500);
    expect(await download(context, probe.id), 'WOPI_UNSIGNED_CONTENT_UNCHANGED').toEqual(
      probe.content,
    );
  });

  test('WOPI_EDIT a signed editor locks, saves and reads back', async ({ context }) => {
    const key = proofKey();

    await login(context, qaCredentials());
    const probe = await uploadProbe(context);
    const token = await wopiToken(context, probe.id);
    const file = `${drive}/api/v1.0/wopi/files/${probe.id}`;
    const contents = `${file}/contents`;
    const lock = { 'X-WOPI-Lock': 'prd149-edit' };
    const override = (url: string, action: string) => ({
      ...proofHeaders(key, token, url),
      ...lock,
      'X-WOPI-Override': action,
    });

    const info = await context.request.get(file, { headers: proofHeaders(key, token, file) });
    expect(info.status(), 'WOPI_CHECK_FILE_INFO').toBe(200);
    expect((await info.json()).Size, 'WOPI_FILE_SIZE').toBe(probe.content.length);

    const locked = await context.request.post(file, { headers: override(file, 'LOCK') });
    expect(locked.status(), 'WOPI_LOCK').toBe(200);
    try {
      // With the lock held, only the missing proof can stop this write.
      const unsigned = await context.request.post(contents, {
        headers: { Authorization: `Bearer ${token}`, ...lock, 'X-WOPI-Override': 'PUT' },
        data: Buffer.from('PRD-149 unsigned write\n'),
      });
      expect(unsigned.status(), 'WOPI_PUT_FILE_UNSIGNED_LOCKED').toBe(500);
      const kept = await context.request.get(contents, {
        headers: proofHeaders(key, token, contents),
      });
      expect(kept.status(), 'WOPI_GET_FILE').toBe(200);
      expect(await kept.body(), 'WOPI_CONTENT_UNCHANGED').toEqual(probe.content);

      const edited = Buffer.from('PRD-149 WOPI edit probe\n');
      const put = await context.request.post(contents, {
        headers: override(contents, 'PUT'),
        data: edited,
      });
      expect(put.status(), 'WOPI_PUT_FILE').toBe(200);
      const after = await context.request.get(contents, {
        headers: proofHeaders(key, token, contents),
      });
      expect(await after.body(), 'WOPI_EDIT_CONTENT').toEqual(edited);
    } finally {
      const unlocked = await context.request.post(file, { headers: override(file, 'UNLOCK') });
      expect(unlocked.status(), 'WOPI_UNLOCK').toBe(200);
    }
  });

  test('WOPI_SHARE a second user reads the shared document', async ({ browser, context }) => {
    const guest = await browser.newContext();
    try {
      await login(context, qaCredentials());
      await login(guest, secondaryCredentials());
      const probe = await uploadProbe(context);

      const me = await guest.request.get(`${drive}/api/v1.0/users/me/`);
      expect(me.status(), 'WOPI_SHARE_GUEST_IDENTITY').toBe(200);
      const guestId = (await me.json()).id;
      expect(guestId, 'WOPI_SHARE_GUEST_ID').toBeTruthy();

      // Before the share the guest does not see the document.
      const before = await guest.request.get(`${drive}/api/v1.0/items/${probe.id}/`);
      expect([403, 404], 'WOPI_SHARE_DENIED_BEFORE').toContain(before.status());

      const share = await context.request.post(`${drive}/api/v1.0/items/${probe.id}/accesses/`, {
        headers: await csrfHeaders(context),
        data: { user_id: guestId, role: 'editor' },
      });
      expect([200, 201], 'WOPI_SHARE_GRANTED').toContain(share.status());

      // After the share the guest reads it and opens its own WOPI session.
      const after = await guest.request.get(`${drive}/api/v1.0/items/${probe.id}/`);
      expect(after.status(), 'WOPI_SHARE_READ').toBe(200);
      const session = await guest.request.get(`${drive}/api/v1.0/items/${probe.id}/wopi/`);
      expect(session.status(), 'WOPI_SHARE_WOPI_SESSION').toBe(200);
    } finally {
      await guest.close();
    }
  });

  const restoredId = process.env.WOPI_TEST_RESTORE_ITEM_ID ?? '';
  const restoredSha = process.env.WOPI_TEST_RESTORE_SHA256 ?? '';

  test('WOPI_RESTORE the restored document keeps its checksum', async ({ context }) => {
    test.skip(
      !restoredId || !restoredSha,
      'Restored document not provided (WOPI_TEST_RESTORE_ITEM_ID, WOPI_TEST_RESTORE_SHA256)',
    );

    await login(context, qaCredentials());
    // The editor session must open on the restored document, and its bytes match.
    await wopiToken(context, restoredId);
    const body = await download(context, restoredId);
    const digest = createHash('sha256').update(body).digest('hex');
    expect(digest, 'WOPI_RESTORE_SHA256').toBe(restoredSha);
  });

  test('WOPI_RESTORE_HOST_API a signed editor reads the restored document', async ({ context }) => {
    test.skip(
      !restoredId || !restoredSha,
      'Restored document not provided (WOPI_TEST_RESTORE_ITEM_ID, WOPI_TEST_RESTORE_SHA256)',
    );
    const key = proofKey();

    await login(context, qaCredentials());
    const token = await wopiToken(context, restoredId);
    const contents = `${drive}/api/v1.0/wopi/files/${restoredId}/contents`;
    const got = await context.request.get(contents, {
      headers: proofHeaders(key, token, contents),
    });
    expect(got.status(), 'WOPI_RESTORE_GET_FILE').toBe(200);
    const digest = createHash('sha256').update(await got.body()).digest('hex');
    expect(digest, 'WOPI_RESTORE_HOST_API_SHA256').toBe(restoredSha);
  });
});
