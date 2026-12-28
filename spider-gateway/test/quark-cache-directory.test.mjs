import assert from "node:assert/strict";
import test from "node:test";
import { playQuarkSourceEpisode, handleCloudPanAction, cloudPanTestSupport } from "../src/cloud-pan.mjs";

function fixture({ secondPage = false } = {}) {
  const folders = [];
  const files = new Map();
  const saves = [];
  const credentials = { quarkCookie: "fixture-cookie" };
  const fetchValue = async (raw, options) => {
    const url = new URL(raw);
    const body = options.body && JSON.parse(options.body);
    if (url.pathname.endsWith("/share/sharepage/detail")) {
      return Response.json({ data: { list: ["one", "two"].map(fid => ({
        fid, share_fid_token: `token-${fid}`, file_name: `${fid}.mp4`, size: 10 * 1024 * 1024
      })) } });
    }
    if (url.pathname.endsWith("/file/sort")) {
      const parent = url.searchParams.get("pdir_fid");
      const page = Number(url.searchParams.get("_page"));
      if (secondPage && parent === "0" && page === 1) {
        return Response.json({ metadata: { _total: 201 }, data: { list: Array.from({ length: 200 }, (_, i) =>
          ({ dir: 1, fid: `other-${i}`, file_name: `other-${i}` })) } });
      }
      return Response.json({ data: { list: [...folders.filter(f => f.parent === parent), ...(files.get(parent) || [])] } });
    }
    if (url.pathname.endsWith("/file")) {
      // Yield so concurrent resource requests can expose duplicate parent creation.
      await new Promise(resolve => setImmediate(resolve));
      const fid = `folder-${folders.length}`;
      folders.push({ dir: 1, fid, parent: body.pdir_fid, file_name: body.file_name });
      return Response.json({ data: { fid } });
    }
    if (url.pathname.endsWith("/share/sharepage/save")) {
      saves.push(body);
      const fid = body.fid_list[0];
      files.set(body.to_pdir_fid, [{ fid: `saved-${fid}`, file_name: `${fid}.mp4`, size: 10 * 1024 * 1024 }]);
      return Response.json({ data: { task_id: fid } });
    }
    if (url.pathname.endsWith("/task")) {
      return Response.json({ data: { save_as: { save_as_top_fids: [`saved-${url.searchParams.get("task_id")}`] } } });
    }
    if (url.pathname.endsWith("/file/v2/play")) {
      return Response.json({ data: { video_list: [{ resolution: "high", video_info: { url: "https://media.example.test/movie.mp4" } }] } });
    }
    assert.fail(`Unexpected Quark operation: ${url.pathname}`);
  };
  const episode = fileId => ({ provider: "quark", shareId: "share", stoken: "token", fileId, fileToken: `token-${fileId}` });
  const play = fileId => playQuarkSourceEpisode(episode(fileId), credentials, fetchValue, false);
  const nativePlay = fileId => handleCloudPanAction({ action: "player", argumentsValue: {
    id: cloudPanTestSupport.encodePayload(episode(fileId)), flag: "夸克网盘-普画", vipFlags: []
  }, credentials, fetchValue });
  return { folders, saves, credentials, play, nativePlay };
}

test("Quark source and native playback share one fixed folder across resources and Cookie refreshes", async () => {
  const f = fixture({ secondPage: true });
  await f.play("one");
  await f.play("two");
  f.credentials.quarkCookie = "refreshed-fixture-cookie";
  await f.play("one");
  await f.nativePlay("two");
  const roots = f.folders.filter(folder => folder.parent === "0");
  assert.deepEqual(roots.map(folder => folder.file_name), ["TVBox"]);
  const cache = f.folders.find(folder => folder.parent === roots[0].fid && folder.file_name === "播放缓存");
  assert.ok(cache);
  assert.equal(f.folders.filter(folder => folder.parent === cache.fid).length, 2);
  assert.equal(f.saves.length, 2, "Existing files must be reused after login refresh and across playback routes");
  assert.ok(f.saves.every(save => f.folders.some(folder => folder.fid === save.to_pdir_fid && folder.parent === cache.fid)));
});

test("Concurrent different Quark resources create only one root and cache folder", async () => {
  const f = fixture();
  await Promise.all([f.play("one"), f.play("two")]);
  assert.equal(f.folders.filter(folder => folder.parent === "0").length, 1);
  assert.equal(f.folders.filter(folder => folder.file_name === "播放缓存").length, 1);
  assert.equal(f.saves.length, 2);
});

test("Quark playback discovers matching separate subtitle files and returns downloadable subtitle tracks", async () => {
  const folders = [];
  const files = new Map();
  const credentials = { quarkCookie: "fixture-cookie" };
  const fetchValue = async (raw, options) => {
    const url = new URL(raw);
    const body = options.body && JSON.parse(options.body);
    if (url.pathname.endsWith("/share/sharepage/detail")) {
      const parent = url.searchParams.get("pdir_fid");
      if (parent === "0") {
        return Response.json({ data: { list: [
          { fid: "ep1", share_fid_token: "t-ep1", file_name: "Show.S01E01.1080p.mkv", size: 20 * 1024 * 1024 },
          { fid: "ep2", share_fid_token: "t-ep2", file_name: "Show.S01E02.1080p.mkv", size: 20 * 1024 * 1024 },
          { fid: "sub1-zh", share_fid_token: "t-sub1", file_name: "Show.S01E01.1080p.chs.ass", size: 42_000 },
          { fid: "sub2-zh", share_fid_token: "t-sub2", file_name: "Show.S01E02.1080p.chs.ass", size: 41_000 },
          { dir: 1, fid: "sub-dir", file_name: "字幕" }
        ] } });
      }
      if (parent === "sub-dir") {
        return Response.json({ data: { list: [
          { fid: "sub1-en", share_fid_token: "t-sub1-en", file_name: "Show.S01E01.eng.srt", size: 30_000 }
        ] } });
      }
    }
    if (url.pathname.endsWith("/file/sort")) {
      const parent = url.searchParams.get("pdir_fid");
      return Response.json({ data: { list: [...folders.filter(f => f.parent === parent), ...(files.get(parent) || [])] } });
    }
    if (url.pathname.endsWith("/file")) {
      const fid = `folder-${folders.length}`;
      folders.push({ dir: 1, fid, parent: body.pdir_fid, file_name: body.file_name });
      return Response.json({ data: { fid } });
    }
    if (url.pathname.endsWith("/share/sharepage/save")) {
      const fid = body.fid_list[0];
      const list = files.get(body.to_pdir_fid) || [];
      const meta = {
        ep1: { file_name: "Show.S01E01.1080p.mkv", size: 20 * 1024 * 1024 },
        "sub1-zh": { file_name: "Show.S01E01.1080p.chs.ass", size: 42_000 },
        "sub1-en": { file_name: "Show.S01E01.eng.srt", size: 30_000 }
      }[fid];
      list.push({ fid: `saved-${fid}`, ...meta });
      files.set(body.to_pdir_fid, list);
      return Response.json({ data: { task_id: fid } });
    }
    if (url.pathname.endsWith("/task")) {
      return Response.json({ data: { save_as: { save_as_top_fids: [`saved-${url.searchParams.get("task_id")}`] } } });
    }
    if (url.pathname.endsWith("/file/download")) {
      return Response.json({ data: body.fids.map(fid => ({ fid, download_url: `https://dl-pc.quark.cn/${fid}.ass` })) });
    }
    if (url.pathname.endsWith("/file/v2/play")) {
      return Response.json({ data: { video_list: [{ resolution: "high", video_info: { url: "https://media.example.test/ep1.mp4" } }] } });
    }
    assert.fail(`Unexpected Quark operation: ${url.pathname}`);
  };
  const episode = { provider: "quark", shareId: "share", stoken: "token", fileId: "ep1", fileToken: "t-ep1" };
  const result = await playQuarkSourceEpisode(episode, credentials, fetchValue, false);
  assert.equal(result.url, "https://media.example.test/ep1.mp4");
  assert.equal(result.subtitles.length, 2);
  assert.equal(result.subtitles[0].name, "Show.S01E01.1080p.chs.ass");
  assert.equal(result.subtitles[0].lang, "zh-Hans");
  assert.equal(result.subtitles[1].name, "Show.S01E01.eng.srt");
  assert.equal(result.subtitles[1].lang, "en");
  assert.equal(result.subtitles[0].header.cookie, "fixture-cookie");
});
