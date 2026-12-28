import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { CatVodManager } from '../src/catvod-manager.mjs';
import { CatVodResponseCache } from '../src/catvod-response-cache.mjs';
import { NodeBundleCache } from '../src/node-bundle-cache.mjs';
import { requiresPlaybackConfirmation } from '../src/readonly-player.mjs';

const artifact = {
  path: fileURLToPath(new URL('../fixtures/fake-catvod-performance.js', import.meta.url)),
  digest: 'performance-fixture'
};
const site = { key: 'performance', api: '/spider/performance/3', ext: '' };

async function setup(t, options = {}) {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-performance-test-'));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: 2000, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024, ...options
  });
  t.after(async () => {
    const exited = [...manager.sessions.values()].filter(s => !s.closed).map(s => once(s.process, 'close'));
    manager.close();
    await Promise.all(exited);
    await rm(root, { recursive: true, force: true });
  });
  return manager;
}

test('concurrent identical detail loads share one provider request', async t => {
  const manager = await setup(t);
  const load = () => manager.invoke(artifact, site, 'detail', { ids: ['film'] });
  const [first, second] = await Promise.all([load(), load()]);
  assert.equal(first.generation, 1);
  assert.equal(second.generation, 1, 'Duplicate details must not wait in the provider queue twice');
  const warm = await load();
  assert.equal(warm.generation, 1, 'Opening a checked resource should reuse its recent detail');
});

test('fresh verification bypasses old details but simultaneous checks share the new request', async t => {
  const manager = await setup(t);
  const ordinary = () => manager.invoke(artifact, site, 'detail', { ids: ['film'], verifyResource: false });
  assert.equal((await ordinary()).generation, 1);
  const fresh = () => manager.invoke(artifact, site, 'detail', { ids: ['film'], verifyResource: true });
  const results = await Promise.all([fresh(), fresh()]);
  assert.deepEqual(results.map(value => value.generation), [2, 2]);
  assert.equal((await ordinary()).generation, 2);
});

test('expired responses reload and signed player responses are never cached', async t => {
  let clock = 100;
  const manager = await setup(t, { responseCacheOptions: { now: () => clock, ttlMs: 1000 } });
  const load = () => manager.invoke(artifact, site, 'home', { filter: true });
  assert.equal((await load()).generation, 1);
  clock += 1001;
  assert.equal((await load()).generation, 2);
  const player = () => manager.invoke(artifact, site, 'player', { flag: 'direct', id: 'film', vipFlags: [] });
  assert.equal((await player()).generation, 3);
  assert.equal((await player()).generation, 4);
});

test('provider configuration, page and filters are isolated and key ordering is immaterial', async t => {
  const manager = await setup(t);
  const category = (extend, page = '1', ext = '') => manager.invoke(artifact, { ...site, ext }, 'category',
    { tid: 'movie', page, filter: true, extend });
  assert.equal((await category({ year: '2026', area: 'CN' })).generation, 1);
  assert.equal((await category({ area: 'CN', year: '2026' })).generation, 1);
  assert.equal((await category({ area: 'CN', year: '2025' })).generation, 2);
  assert.equal((await category({ area: 'CN', year: '2025' }, '2')).generation, 3);
  assert.equal((await category({ area: 'CN', year: '2025' }, '2', 'different-config')).generation, 4);
});

test('failed and empty responses are retried, and callers cannot mutate shared cached values', async () => {
  const cache = new CatVodResponseCache();
  let calls = 0;
  const load = operation => cache.load('fixture', 'detail', async () => { calls++; return operation(); });
  await assert.rejects(load(() => { throw new Error('fixture failure'); }));
  await load(() => ({ list: [] }));
  const result = await load(() => ({ list: [{ vod_id: 'film' }] }));
  result.list[0].vod_id = 'mutated';
  assert.equal((await load(() => assert.fail('cached response expected'))).list[0].vod_id, 'film');
  assert.equal(calls, 3);
});

test('response cache limits both entry count and byte size', async () => {
  const cache = new CatVodResponseCache({ maxEntries: 2, maxBytes: 150 });
  const response = { list: [{ vod_id: 'film' }] };
  for (const key of ['first', 'second', 'third']) await cache.load(key, 'detail', async () => response);
  assert.equal(cache.entries.size, 2);
  assert.equal(cache.entries.has('first'), false);
  await cache.load('huge', 'detail', async () => ({ list: [{ vod_id: 'x'.repeat(200) }] }));
  assert.equal(cache.entries.has('huge'), false);
  assert.ok(cache.bytes <= 150);
});

test('cloud routes, flags, descriptors and share links stay pending even inside ordinary sites', () => {
  for (const args of [
    { id: 'opaque', flag: '夸克原画' },
    { id: 'https://pan.quark.cn/s/fixture', flag: '直连' },
    { id: Buffer.from(JSON.stringify({ providerId: 'quark' })).toString('base64'), flag: '来源一' }
  ]) assert.equal(requiresPlaybackConfirmation(site, args), true);
  assert.equal(requiresPlaybackConfirmation({ api: '/spider/wogg/3' }, { id: 'opaque' }), true);
  assert.equal(requiresPlaybackConfirmation(site, { id: 'opaque', flag: '在线' }), false);
});

test('slow async provider timeout does not kill the CatVod session or fail concurrent sites', async t => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-slow-iso-'));
  const bundlePath = path.join(root, 'slow.js');
  await writeFile(bundlePath, `
    var A=null,B=1,D={};async function C(t){A={
      register(){},async ready(){},async close(){},
      inject(){const respond=value=>({body:JSON.stringify(value),statusCode:200,json(){return value;}});return {
        get:async()=>respond({video:{sites:[{key:"slow",api:"/spider/slow/3"},{key:"fast",api:"/spider/fast/3"}]}}),
        post(route){return {payload:async()=>{
          if(route.endsWith("/init"))return respond({});
          if(route.includes("/slow/"))await new Promise(resolve=>setTimeout(resolve,1200));
          return respond({list:[{vod_id:route,vod_name:"ok"}]});
        }};}
      };}
    },A.register(D),A.listen({port:process.env.DEV_HTTP_PORT||0,host:"127.0.0.1"})}async function E(){A&&(await A.close()),A=null}0&&(module.exports={start,stop});
  `);
  const manager = await setup(t, { workerTimeoutMs: 400 });
  const slowArtifact = { path: bundlePath, digest: 'slow-isolation-fixture' };
  const slowSite = { key: 'slow', api: '/spider/slow/3', ext: '' };
  const fastSite = { key: 'fast', api: '/spider/fast/3', ext: '' };
  // Warm session once.
  await manager.catalog(slowArtifact);
  const initialSession = manager.sessions.get(slowArtifact.digest);
  const [slowResult, fastResult] = await Promise.allSettled([
    manager.invoke(slowArtifact, slowSite, 'search', { keyword: 'test' }),
    manager.invoke(slowArtifact, fastSite, 'search', { keyword: 'test' })
  ]);
  assert.equal(slowResult.status, 'rejected');
  assert.equal(slowResult.reason?.code, 'CATVOD_TIMEOUT');
  assert.equal(fastResult.status, 'fulfilled');
  assert.equal(fastResult.value.list[0].vod_name, 'ok');
  assert.equal(manager.sessions.get(slowArtifact.digest), initialSession,
    'Slow async provider must not terminate the shared CatVod session');
  await rm(root, { recursive: true, force: true });
});

test('NodeBundleCache falls back to verified cached bundle when manifest refresh fails transiently', async t => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'bundle-fallback-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const scriptBody = Buffer.from('console.log("cached-bundle");\n');
  const expectedMD5 = createHash('md5').update(scriptBody).digest('hex');
  let failManifest = false;
  const cache = new NodeBundleCache({
    nodeBundleCacheDir: root,
    nodeBundleAllowedURLs: ['https://example.test/index.js.md5', 'https://example.test/index.js'],
    nodeBundleAllowPrivateNetwork: true,
    nodeBundleMaxBytes: 1024 * 1024,
    nodeBundleDownloadTimeoutMs: 2000,
    artifactCacheTTLms: 1,
    fetchValue: async url => {
      if (String(url).endsWith('.md5')) {
        if (failManifest) throw new Error('network unreachable');
        return new Response(expectedMD5, { status: 200 });
      }
      return new Response(scriptBody, { status: 200 });
    }
  });
  const first = await cache.resolve('https://example.test/index.js.md5');
  assert.ok(first.digest);
  await new Promise(resolve => setTimeout(resolve, 10));
  failManifest = true;
  const second = await cache.resolve('https://example.test/index.js.md5');
  assert.equal(second.digest, first.digest);
  assert.equal(second.path, first.path);
});
