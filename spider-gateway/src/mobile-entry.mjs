import path from 'node:path';
import { loadConfig } from './config.mjs';
import { createGateway } from './server.mjs';
import { CatVodManager } from './catvod-manager.mjs';
import { NodeBundleCache } from './node-bundle-cache.mjs';
import { createMobileCatVodProcess } from './mobile-catvod-process.mjs';

function closeServerQuietly(server) {
  if (!server) return;
  try { server.closeAllConnections?.(); } catch { /* ignore */ }
  try { server.close(); } catch { /* ignore */ }
}

// This binding is available only on the native engine thread. Credentials never
// enter argv, environment variables, bootstrap files or provider workers.
export async function startMobileGateway(bridge, dependencies = {}) {
  const initial = JSON.parse(bridge.configuration());
  const config = loadConfig(initial);
  Object.assign(config, {
    host: '127.0.0.1', port: 0, workerCommand: '',
    cacheDir: path.join(initial.cacheRoot, 'jars'),
    nodeBundleCacheDir: path.join(initial.cacheRoot, 'bundles'),
    nodeBundleRuntimeDir: path.join(initial.cacheRoot, 'runtime'),
    nodeBundleAllowHTTP: initial.nodeBundleAllowedURLs.some(url => url.startsWith('http://')),
    catVodMaxSessions: 1, catVodIdleMs: 180_000
  });
  const nodeBundleCache = dependencies.nodeBundleCache || new NodeBundleCache(config);
  const catVod = dependencies.catVod || new CatVodManager({ ...config, createProcess: createMobileCatVodProcess });
  const beforeRequest = () => {
    const current = JSON.parse(bridge.configuration());
    nodeBundleCache.allowedURLs = current.nodeBundleAllowedURLs;
    nodeBundleCache.allowHTTP = current.nodeBundleAllowedURLs.some(url => url.startsWith('http://'));
    config.cloudConfig = current.cloudConfig || {};
    config.token = current.token;
  };

  let activeGateway = createGateway(config, {
    ...dependencies,
    nodeBundleCache,
    catVod,
    beforeRequest
  });
  const address = await activeGateway.listen();
  bridge.ready(`http://127.0.0.1:${address.port}`);

  let rebinding = null;
  async function rebind() {
    if (rebinding) return rebinding;
    rebinding = (async () => {
      const previousServer = activeGateway?.server;
      closeServerQuietly(previousServer);
      // Drop idle provider workers whose outbound sockets may have been revoked while suspended.
      catVod.sweep?.(Date.now() + config.catVodIdleMs);
      const nextGateway = createGateway(config, {
        ...dependencies,
        nodeBundleCache,
        catVod,
        beforeRequest
      });
      const nextAddress = await nextGateway.listen();
      activeGateway = nextGateway;
      bridge.ready(`http://127.0.0.1:${nextAddress.port}`);
      return nextAddress;
    })().catch(() => {
      bridge.failed();
    }).finally(() => {
      rebinding = null;
    });
    return rebinding;
  }

  if (typeof bridge.onRebind === 'function') {
    bridge.onRebind(() => { void rebind(); });
  }

  return {
    get server() { return activeGateway.server; },
    listen: () => activeGateway.listen(),
    rebind,
    close: () => activeGateway.close()
  };
}

if (process.argv[1]?.endsWith('/mobile-entry.mjs')) {
  const bridge = process._linkedBinding('tvbox_mobile');
  startMobileGateway(bridge).catch(() => bridge.failed());
}
