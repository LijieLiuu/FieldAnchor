// Browser-free checks. This evaluates the actual inline controller with a tiny DOM shim.
// It does not validate CSS, rendering, browser accessibility APIs or hardware playback.
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import { runInNewContext } from "node:vm";
const file = process.argv[2] || "Frame-43.html";
const html = readFileSync(file, "utf8");
// Execute only the local controller. A supplied HTML file may contribute data only.
const template = readFileSync(new URL("./viewer.html.in", import.meta.url), "utf8");
const pieces = template.split("__EVIDENCE__");
assert.equal(pieces.length, 2);
const [prefix, suffix] = pieces;
assert.ok(html.startsWith(prefix) && html.endsWith(suffix), "Page differs from this template");
const raw = html.slice(prefix.length, -suffix.length);
assert.ok(!raw.includes("<"), "Unexpected markup in evidence");
assert.ok(template.includes("default-src 'none'; img-src data:"));
assert.ok(!/https?:\/\/|<link\b|<iframe\b|<script\s+src=|<img[^>]*\ssrc=|\/Users\/|\/private\/tmp\//.test(html));
const scripts = [...template.matchAll(/<script\b[^>]*>([\s\S]*?)<\/script>/g)];
assert.equal(scripts.length, 2);
assert.equal(scripts[0][1], "__EVIDENCE__");
const store = JSON.parse(raw);
const rows = ["original", "fresh"];
const modes = ["default", "rational"];
const all = Array.from({length:240}, (_, i) => i);
assert.equal(store.original.take, store.fresh.take);
assert.notEqual(store.original.digest, store.fresh.digest);
assert.match(store.original.take, /^[a-f0-9]{64}$/);
for (const id of rows) {
  const clip = store[id];
  assert.match(clip.digest, /^[a-f0-9]{64}$/);
  assert.deepEqual(clip.rational, all);
  assert.equal(clip.images.length, all.length);
  assert.equal(clip.default.length, all.length);
  assert.deepEqual(clip.fullSync, all.filter(i => clip.default[i] === i));
  assert.equal(clip.fullSync.length, 9);
  // The page describes a unique closest keyframe. Reject any tie instead of
  // inferring a tiebreak from these two files, which have only odd strides.
  for (const i of all) {
    const distance = Math.min(...clip.fullSync.map(j => Math.abs(i - j)));
    const closest = clip.fullSync.filter(j => Math.abs(i - j) === distance);
    assert.deepEqual(closest, [clip.default[i]], id + " closest keyframe at " + i);
  }
  // Separate requests between frame starts do hit exact ties. Check the
  // recorded triplets before, at and after all eight midpoints in each file.
  assert.equal(clip.midpoints.length, 8);
  clip.midpoints.forEach((row, i) => {
    const left = clip.fullSync[i], right = clip.fullSync[i+1];
    assert.equal(row.tick, (left + right) * 1000);
    assert.deepEqual(row.default, [left, left, right]);
    assert.deepEqual(row.exact, [-1,0,1].map(offset => Math.floor((row.tick + offset) / 2000)));
  });
}
assert.equal(all.filter(i => store.original.default[i] !== store.fresh.default[i]).length, 197);
assert.match(template, /No picture start was a tie\./);
assert.match(template, /<input id="slider" type="range" min="0" max="239" value="43" step="1"/);
assert.match(template, /<dialog id="method" aria-labelledby="method-title">/);
assert.match(template, /<button id="close" autofocus>/);
assert.match(template, /<dialog id="tick-dialog" aria-labelledby="tick-title" aria-describedby="tick-intro">/);
assert.match(template, /<button id="tick-close" autofocus>/);
assert.equal(new Set(store.frames).size, store.frames.length);
for (const jpeg of store.frames) {
  const buffer = Buffer.from(jpeg, "base64");
  assert.equal(buffer.readUInt16BE(0), 0xffd8);
  assert.equal(buffer.readUInt16BE(buffer.length-2), 0xffd9);
  const sof = buffer.indexOf(Buffer.from([0xff, 0xc0]));
  assert.ok(sof > 0);
  assert.equal(buffer.readUInt16BE(sof+5), 180);
  assert.equal(buffer.readUInt16BE(sof+7), 320);
}
class Element {
  dataset = {};
  props = {};
  listeners = {};
  children = [];
  style = { setProperty(k,v) {this[k] = v;} };
  setAttribute(k,v) {this.props[k] = String(v);}
  addEventListener(k,f) {this.listeners[k] = f;}
  appendChild(node) {this.children.push(node);}
  showModal() {this.open = true;}
  close() {this.open = false;}
  send(event) { if (!this.disabled) this.listeners[event]({target:this}); }
}
const nodes = {};
for (const [,key] of template.matchAll(/\bid="([^"]+)"/g)) {
  assert.ok(!(key in nodes), "Duplicate identifier " + key);
  nodes[key] = new Element();
}
const $ = id => {
  assert.ok(id in nodes, "Missing node " + id);
  return nodes[id];
};
for (const [,key] of template.matchAll(/(?:aria-(?:describedby|labelledby)|for)="([^"]+)"/g)) $(key);
$("evidence").textContent = raw;
runInNewContext(scripts[1][1], {document: {getElementById:$, createElement:() => new Element()}}, {timeout:3000});
const click = id => $(id).send("click");
const drag = i => { $("slider").value = String(i); $("slider").send("input"); };
const changes = [0,15,43,44,71,73,100,102,129,131,158,160,187,189,216,218];
assert.deepEqual(changes, all.filter(i => rows.some(id => store[id].default[i] !== store[id].default[i-1])));
const asPercent = i => 100*i/239 + "%";
const duration = frames => Number((Math.abs(frames)*100/3).toFixed(1)) + " ms";
const label = {original:"Original export", fresh:"Fresh export", request:"Requested picture from the original export"};
const frames = n => n + (n === 1 ? " frame" : " frames");
// Independently locate every transition where a request lies on different
// sides of the midpoint in the two exports.
function midpoint(id, i) {
  const keys = store[id].fullSync;
  const left = keys.filter(j => j <= i).at(-1);
  const right = keys.find(j => j >= i);
  return {right, middle: (left + right) / 2};
}
function checkExplanation(i, mode, fresh, original) {
  const text = $("explain").textContent;
  if (mode === "rational") {
    assert.match(text, /^Zero tolerance .*both files at all 240 exact start times\.$/);
  } else if (original > i && fresh < i) {
    const a = midpoint("original",i), b = midpoint("fresh",i);
    assert.ok(a.middle < i && i < b.middle);
    assert.ok(text.includes("keyframe moved from " + a.right + " to " + b.right + "."));
    assert.ok(text.includes("midpoint shifted from " + a.middle + " to " + b.middle + ","));
    assert.ok(text.endsWith("changed from " + original + " to " + fresh + "."));
  } else if (original !== fresh) {
    assert.ok(text.includes("to " + i + " was " + fresh + " in the fresh export and " + original + " in the original."));
  } else if (i === fresh) {
    assert.ok(text.includes("Index " + i + " is a keyframe in both files."));
  } else {
    assert.ok(text.includes("share the same closest keyframe at index " + fresh + "."));
  }
}
let states = 0;
function check(i, mode) {
  states++;
  const fresh = store.fresh[mode][i], original = store.original[mode][i];
  const gap = Math.abs(fresh-original);
  assert.equal($("title").textContent, gap ? "Picture times " + duration(gap) + " apart" :
    "Both returned index " + fresh);
  const intro = $("intro").textContent;
  assert.ok(intro.endsWith("Index " + i + " is picture " + (i+1) + " in the app."));
  if (gap) assert.ok(intro.startsWith("Recorded selections differ by " + frames(gap) + "."));
  else if (fresh === i) assert.ok(intro.startsWith("Both recorded selections matched the request."));
  else assert.ok(intro.startsWith("Both recorded selections missed by " + frames(Math.abs(fresh-i)) + "."));
  checkExplanation(i, mode, fresh, original);
  assert.equal(Number($("slider").value), i);
  assert.equal($("slider").props["aria-valuetext"], "Index " + i + ", picture " + (i+1) + " in the app, range 0 to 239");
  assert.equal(Number($("readout").textContent), i);
  assert.equal($("chart").style["--pos"], asPercent(i));
  assert.equal($("requestFraction").textContent, i + "/30 s");
  assert.equal($("prev").disabled, i === 0);
  assert.equal($("next").disabled, i >= 218);
  const summary = $("summary").textContent;
  assert.ok(summary.startsWith((mode === "rational" ? "Zero" : "Default") + " tolerance. Requested index " + i +
    ", picture " + (i+1) + " in the app. Fresh export " + fresh + ". Original export " + original + "."));
  assert.ok(summary.endsWith(gap ? "Picture times " + duration(gap) + " apart." : "Picture times match."));
  for (const m of modes) assert.equal($(m).props["aria-pressed"],String(mode === m));
  for (const id of ["request", ...rows]) {
    const exportData = store[id === "request" ? "original" : id];
    const j = id === "request" ? i : exportData[mode][i];
    const n = exportData.images[j];
    assert.ok(Number.isInteger(n) && n >= 0 && n < store.frames.length);
    assert.equal(Number($(id + "Index").textContent),j);
    assert.equal($(id + "Pic").src, "data:image/jpeg;base64," + store.frames[n]);
    assert.equal($(id + "Pic").alt, label[id] + ", Hidden stop at index " + j +
      ", picture " + (j+1) + " in the app, " + (j/30).toFixed(4) + " seconds.");
    assert.equal($(id + "Time").textContent, (j/30).toFixed(4) + " s");
    if (id === "request") continue;
    assert.equal($(id + "Diff").textContent, "· " + duration(j-i));
    assert.equal($(id + "Offset").textContent, j === i ? "Exact frame" :
      frames(Math.abs(j-i)) + (j > i ? " late" : " early"));
    assert.equal($(id + "Map").props["aria-label"],label[id] + " keyframes at " +
      exportData.fullSync.join(", ") + ". Returned index " + j + ".");
    const marks = $(id + "Map").children;
    assert.equal(marks.length, exportData.fullSync.length + 2);
    exportData.fullSync.forEach((sync, k) => {
      assert.equal(marks[k].style.left, asPercent(sync));
      assert.equal(marks[k].dataset.active, String(sync === j));
      assert.equal(Number(marks[k].children[0].textContent), sync);
    });
    assert.equal(marks.at(-2).style.width,asPercent(Math.abs(j-i)));
    assert.equal(marks.at(-2).style.left,asPercent(Math.min(j,i)));
    assert.equal(marks.at(-1).style.left,asPercent(j));
  }
}
check(43,"default");
assert.equal($("title").textContent, "Picture times 900 ms apart");
assert.equal($("originalIndex").textContent,56);
assert.equal($("freshIndex").textContent,29);
assert.equal($("takeHash").textContent, store.original.take);
for (const id of rows) assert.equal($(id + "Hash").textContent, store[id].digest);
for (const mode of modes) {
  for (const i of all) {
    click(mode);
    drag(i); check(i,mode);
    click("details"); assert.equal($("method").open,true);
    click("close"); assert.equal($("method").open,false);
    check(i,mode);
    click("prev"); check(changes.filter(j => j<i).at(-1) ?? i,mode);
    drag(i); click("next"); check(changes.find(j => j>i) ?? i,mode);
    drag(i); click(mode==="rational" ? "default" : "rational");
    check(i,mode==="rational" ? "default" : "rational");
    click(mode); check(i,mode);
    click("reset"); check(43,"default");
  }
}
function checkTick(file, mode) {
  states++;
  const original = file === "original";
  const tick = original ? 85000 : 87000;
  const sample = original ? 42 : 43;
  const late = original ? 56 : 58;
  assert.equal($("tick-dialog").open,true);
  for (const button of [...rows,"default","exact"]) {
    assert.equal($("tick-" + button).props["aria-pressed"], String(button === file || button === mode));
  }
  assert.equal($("tick-pair").className, "tick-pair " + file);
  assert.equal($("tick-interval").textContent, "Both requests land in picture " + (sample+1) +
    " (index " + sample + "), covering ticks " + (original ? "84,000–85,999." : "86,000–87,999."));
  if (mode === "default") {
    assert.equal($("tick-gap").textContent, "Picture times " + (original ? "900" : "966.667") + " ms apart");
    assert.ok($("tick-note").textContent.includes("midpoint between keyframes 29 and " + late));
    assert.ok($("tick-note").textContent.endsWith("switched to " + late + "."));
  } else {
    assert.equal($("tick-gap").textContent, "Both returned index " + sample);
    assert.ok($("tick-note").textContent.includes(original ? "tick 84,000" : "tick 86,000"));
  }
  for (const [k, side] of ["left","right"].entries()) {
    const request = (tick + k).toLocaleString("en-US"), id = "tick-" + side;
    const slot = mode === "exact" ? sample : k ? late : 29;
    const start = (slot * 2000).toLocaleString("en-US");
    assert.equal($(id + "-time").textContent, request + " ticks");
    assert.equal($(id + "-index").textContent, "Index " + slot);
    assert.equal($(id + "-pts").textContent, "PTS " + start + " ticks");
    assert.equal($(id).src, "data:image/jpeg;base64," + store.frames[store[file].images[slot]]);
    assert.equal($(id).alt, label[file] + ", request at tick " + request +
      " returned index " + slot + ", starting at tick " + start + ".");
  }
}
// Neither file nor policy in this comparison can change the main request.
for (const [i, mainMode] of [[43,"default"],[137,"rational"]]) {
  drag(i); click(mainMode);
  click("tick"); checkTick("original","default");
  click("tick-exact"); checkTick("original","exact");
  click("tick-fresh"); checkTick("fresh","exact");
  click("tick-default"); checkTick("fresh","default");
  click("tick-original"); checkTick("original","default");
  click("tick-fresh"); click("tick-exact"); checkTick("fresh","exact");
  click("tick-close"); assert.equal($("tick-dialog").open,false);
  check(i,mainMode);
}
console.log(file + " passed " + states + " state checks including both modes at every request, all change jumps, " +
  "midpoints, alternative text, reset, both dialogs and " + store.frames.length + " JPEG dimensions.");
