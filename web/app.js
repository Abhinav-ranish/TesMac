"use strict";
// TesMac car page: PIN pairing, H.264 over Media Source Extensions (JPEG fallback),
// PCM audio through Web Audio, and touch-to-mouse input. Works on plain http.
//
// Protocol: one WebSocket at ws://<host>/ws. Text frames are JSON control messages,
// binary frames are media with a one-byte tag.
//
// Car -> Mac (JSON, field "t"):
//   auth   {pin, w, h, mse, audio}  first message; w/h = screen size in device pixels,
//                                   mse = can play H.264 through Media Source Extensions
//   view   {w, h}                   screen size changed (resize, full screen)
//   mode   {jpeg}                   switch this car to JPEG frames
//   audio  {on}                     start or stop sending audio
//   kf     {}                       resend the init segment and a keyframe
//   q      {v: "motion"|"detail"}   stream quality
//   size   {v: "normal"|"large"|"larger"}  text size (virtual display resolution)
//   p      {k: "down"|"move"|"up"|"cancel", x, y, b}  pointer; x/y in 0..1, b 0 = left, 2 = right
//   wheel  {dx, dy, x, y}           scroll in pixels
//   text   {s}                      type a string
//   key    {k}                      special key: Enter, Backspace, Tab, Escape, Arrow*, ...
//
// Mac -> car:
//   JSON  auth  {ok, error?}         PIN result
//   JSON  jpeg-required {}           the Mac can't encode H.264; switch to JPEG
//   JSON  codec {codec, w, h}        before each keyframe; codec like "avc1.640028"
//   bin   0x01 + fMP4 init segment (ftyp + moov)
//   bin   0x02 + fMP4 media segment (moof + mdat), one frame each
//   bin   0x03 + JPEG frame
//   bin   0x04 + uint32 LE sample rate + interleaved stereo Int16 LE PCM

const $ = (id) => document.getElementById(id);
const TAG = { INIT: 1, MEDIA: 2, JPEG: 3, AUDIO: 4 };

const state = {
  ws: null,
  pin: localStorage.getItem("tesmac.pin") || "",
  authed: false,
  mse: false,
  jpegMode: false,
  codec: null,
  ms: null,
  sb: null,
  queue: [],
  waitForInit: true,
  frames: 0,
  audioCtx: null,
  audioOn: false,
  nextAudio: 0,
  quality: localStorage.getItem("tesmac.quality") || "motion",
  size: localStorage.getItem("tesmac.size") || "normal",
  retry: null,
};

const video = $("video");
const jpegImg = $("jpeg");

function supportsMSE() {
  return !!(window.MediaSource && MediaSource.isTypeSupported('video/mp4; codecs="avc1.640028"'));
}

// ---------- PIN screen ----------

function renderPin() {
  $("pin-display").textContent = (state.pin + "____").slice(0, 4);
}

function buildKeypad() {
  const keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "Clear", "0", "Del"];
  for (const k of keys) {
    const b = document.createElement("button");
    b.textContent = k;
    b.addEventListener("click", () => {
      if (k === "Clear") state.pin = "";
      else if (k === "Del") state.pin = state.pin.slice(0, -1);
      else if (state.pin.length < 4) state.pin += k;
      renderPin();
      if (state.pin.length === 4) connect();
    });
    $("keypad").appendChild(b);
  }
  renderPin();
}

function showConnect(error) {
  $("connect").classList.remove("hidden");
  $("stage").classList.add("hidden");
  $("connect-error").textContent = error || "";
}

function showStage() {
  $("connect").classList.add("hidden");
  $("stage").classList.remove("hidden");
}

// ---------- Connection ----------

function viewportPixels() {
  const dpr = window.devicePixelRatio || 1;
  return { w: Math.round(window.innerWidth * dpr), h: Math.round(window.innerHeight * dpr) };
}

function connect() {
  clearTimeout(state.retry);
  if (state.ws) { state.ws.onclose = null; state.ws.close(); }
  state.mse = supportsMSE();
  state.jpegMode = !state.mse;
  const ws = new WebSocket(`ws://${location.host}/ws`);
  ws.binaryType = "arraybuffer";
  state.ws = ws;

  ws.onopen = () => {
    const { w, h } = viewportPixels();
    send({ t: "auth", pin: state.pin, w, h, mse: state.mse, audio: state.audioOn });
  };
  ws.onmessage = (ev) => {
    if (typeof ev.data === "string") onControl(JSON.parse(ev.data));
    else onBinary(new Uint8Array(ev.data));
  };
  ws.onclose = () => {
    state.ws = null;
    if (state.authed) {
      banner("Connection lost. Reconnecting...");
      state.retry = setTimeout(connect, 2000);
    } else if ($("connect-error").textContent === "") {
      showConnect("Can't reach TesMac. Is the Mac on the same network?");
    }
  };
}

function send(obj) {
  if (state.ws && state.ws.readyState === WebSocket.OPEN) state.ws.send(JSON.stringify(obj));
}

function onControl(m) {
  if (m.t === "auth") {
    if (!m.ok) {
      state.authed = false;
      state.pin = "";
      localStorage.removeItem("tesmac.pin");
      renderPin();
      showConnect(m.error || "Wrong PIN");
      return;
    }
    state.authed = true;
    state.codec = null; // the Mac may have restarted: always build a fresh player
    localStorage.setItem("tesmac.pin", state.pin);
    banner("");
    showStage();
    showToolbar();
    send({ t: "q", v: state.quality });
    send({ t: "size", v: state.size });
    updateButtons();
    if (state.jpegMode) useJPEG("This browser can't play the video stream; using image mode.");
  } else if (m.t === "jpeg-required") {
    useJPEG("H.264 unavailable on the Mac; using image mode.");
  } else if (m.t === "codec") {
    if (!state.jpegMode && m.codec !== state.codec) setupMSE(m.codec);
  }
}

// ---------- Video: Media Source Extensions ----------

function setupMSE(codec) {
  state.codec = codec;
  state.sb = null;
  state.queue = [];
  state.waitForInit = true;
  const type = `video/mp4; codecs="${codec}"`;
  if (!MediaSource.isTypeSupported(type)) {
    useJPEG(`Video format ${codec} unsupported; using image mode.`);
    return;
  }
  const ms = new MediaSource();
  state.ms = ms;
  video.classList.remove("hidden");
  jpegImg.classList.add("hidden");
  if (video.src) URL.revokeObjectURL(video.src);
  video.src = URL.createObjectURL(ms);
  ms.addEventListener("sourceopen", () => {
    if (state.ms !== ms) return;
    try {
      const sb = ms.addSourceBuffer(type);
      sb.mode = "segments";
      sb.addEventListener("updateend", () => { pump(); chaseLive(); });
      sb.addEventListener("error", () => recoverVideo());
      state.sb = sb;
      send({ t: "kf" }); // server resends init segment + keyframe
    } catch (e) {
      useJPEG("Video setup failed; using image mode.");
    }
  }, { once: true });
}

function onBinary(bytes) {
  const tag = bytes[0];
  const body = bytes.subarray(1);
  if (tag === TAG.INIT || tag === TAG.MEDIA) {
    if (state.jpegMode) return;
    if (tag === TAG.INIT) state.waitForInit = false;
    else if (state.waitForInit) return;
    state.queue.push(body);
    if (state.queue.length > 90) {
      // Fell far behind (tab hidden, slow decode): restart from the next keyframe.
      state.queue = [];
      state.waitForInit = true;
      send({ t: "kf" });
      return;
    }
    pump();
    state.frames++;
  } else if (tag === TAG.JPEG) {
    if (state.jpegMode) showJPEG(body);
  } else if (tag === TAG.AUDIO) {
    playAudio(body);
  }
}

function pump() {
  const sb = state.sb;
  if (!sb || sb.updating || state.queue.length === 0) return;
  // Append everything queued in one go to keep up with 60 fps.
  const parts = state.queue.splice(0);
  let total = 0;
  for (const p of parts) total += p.length;
  const buf = new Uint8Array(total);
  let off = 0;
  for (const p of parts) { buf.set(p, off); off += p.length; }
  try {
    sb.appendBuffer(buf);
  } catch (e) {
    if (e.name === "QuotaExceededError") trimBuffer(true);
    else recoverVideo();
  }
}

let lastTrim = 0;
function trimBuffer(force) {
  const sb = state.sb;
  if (!sb || sb.updating || !video.buffered.length) return;
  const now = performance.now();
  if (!force && now - lastTrim < 5000) return;
  lastTrim = now;
  const start = video.buffered.start(0);
  const cut = video.currentTime - 3;
  if (cut > start + 1) {
    try { sb.remove(start, cut); } catch (e) { /* ignore */ }
  }
}

// Keep playback pinned to the newest frame: this is a live screen, not a movie.
function chaseLive() {
  const b = video.buffered;
  if (!b.length) return;
  const end = b.end(b.length - 1);
  const start = b.start(b.length - 1);
  if (video.currentTime < start) video.currentTime = start;
  const lag = end - video.currentTime;
  if (lag > 0.5) video.currentTime = Math.max(start, end - 0.05);
  else video.playbackRate = lag > 0.15 ? 1.15 : 1.0;
  if (video.paused) video.play().catch(() => {});
  trimBuffer(false);
}

function recoverVideo() {
  if (state.jpegMode) return;
  state.codec = null; // the next codec message rebuilds the player
  send({ t: "kf" });
}

video.addEventListener("error", () => {
  if (!state.jpegMode) useJPEG("Video playback failed; using image mode.");
});

// ---------- Video: JPEG fallback ----------

function useJPEG(reason) {
  state.jpegMode = true;
  state.sb = null;
  state.ms = null;
  video.removeAttribute("src");
  video.classList.add("hidden");
  jpegImg.classList.remove("hidden");
  send({ t: "mode", jpeg: true });
  if (reason) banner(reason, 5000);
}

let jpegBusy = false;
function showJPEG(body) {
  if (jpegBusy) return; // drop frames rather than fall behind
  jpegBusy = true;
  const url = URL.createObjectURL(new Blob([body], { type: "image/jpeg" }));
  jpegImg.onload = jpegImg.onerror = () => {
    URL.revokeObjectURL(url);
    jpegBusy = false;
  };
  jpegImg.src = url;
  state.frames++;
}

// ---------- Audio ----------

function setAudio(on) {
  state.audioOn = on;
  if (on) {
    if (!state.audioCtx) {
      const Ctx = window.AudioContext || window.webkitAudioContext;
      state.audioCtx = new Ctx({ latencyHint: "interactive" });
    }
    state.audioCtx.resume();
    state.nextAudio = 0;
  }
  send({ t: "audio", on });
  updateButtons();
}

function playAudio(body) {
  const ctx = state.audioCtx;
  if (!state.audioOn || !ctx || body.length < 8) return;
  const view = new DataView(body.buffer, body.byteOffset, body.byteLength);
  const rate = view.getUint32(0, true);
  const frames = Math.floor((body.length - 4) / 4);
  if (!frames || !rate) return;
  const buf = ctx.createBuffer(2, frames, rate);
  const l = buf.getChannelData(0);
  const r = buf.getChannelData(1);
  for (let i = 0; i < frames; i++) {
    l[i] = view.getInt16(4 + i * 4, true) / 32768;
    r[i] = view.getInt16(6 + i * 4, true) / 32768;
  }
  const now = ctx.currentTime;
  // Small jitter buffer; if we drift too far ahead, snap back to keep audio in sync with video.
  if (state.nextAudio < now + 0.02 || state.nextAudio > now + 0.35) state.nextAudio = now + 0.08;
  const src = ctx.createBufferSource();
  src.buffer = buf;
  src.connect(ctx.destination);
  src.start(state.nextAudio);
  state.nextAudio += buf.duration;
}

// ---------- Touch input ----------

const touch = $("touch");
const pointers = new Map();
let gesture = null; // { mode: "pending" | "drag" | "scroll" | "done", startX, startY, timer }

function contentRect() {
  const el = state.jpegMode ? jpegImg : video;
  const r = el.getBoundingClientRect();
  const mw = state.jpegMode ? jpegImg.naturalWidth : video.videoWidth;
  const mh = state.jpegMode ? jpegImg.naturalHeight : video.videoHeight;
  if (!mw || !mh) return r;
  const scale = Math.min(r.width / mw, r.height / mh);
  const w = mw * scale, h = mh * scale;
  return { left: r.left + (r.width - w) / 2, top: r.top + (r.height - h) / 2, width: w, height: h };
}

function norm(x, y) {
  const r = contentRect();
  return { x: (x - r.left) / r.width, y: (y - r.top) / r.height };
}

function sendPointer(k, x, y, b) {
  const p = norm(x, y);
  send({ t: "p", k, x: p.x, y: p.y, b: b || 0 });
}

let pendingMove = null;
function queueMove(x, y) {
  if (!pendingMove) requestAnimationFrame(() => {
    const m = pendingMove;
    pendingMove = null;
    if (m) sendPointer("move", m.x, m.y);
  });
  pendingMove = { x, y };
}

touch.addEventListener("pointerdown", (e) => {
  touch.setPointerCapture(e.pointerId);
  pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  if (e.pointerType === "mouse") {
    sendPointer("down", e.clientX, e.clientY, e.button === 2 ? 2 : 0);
    return;
  }
  if (pointers.size === 1) {
    const g = { mode: "pending", startX: e.clientX, startY: e.clientY, timer: 0 };
    // Long press = right click.
    g.timer = setTimeout(() => {
      if (gesture === g && g.mode === "pending") {
        sendPointer("down", g.startX, g.startY, 2);
        sendPointer("up", g.startX, g.startY, 2);
        g.mode = "done";
        if (navigator.vibrate) navigator.vibrate(15);
      }
    }, 550);
    gesture = g;
  } else if (pointers.size === 2 && gesture) {
    clearTimeout(gesture.timer);
    if (gesture.mode === "drag") sendPointer("up", e.clientX, e.clientY);
    gesture.mode = "scroll";
    gesture.last = centroid();
  } else if (pointers.size === 3) {
    showToolbar();
    if (gesture) gesture.mode = "done";
  }
});

function centroid() {
  let x = 0, y = 0;
  for (const p of pointers.values()) { x += p.x; y += p.y; }
  return { x: x / pointers.size, y: y / pointers.size };
}

touch.addEventListener("pointermove", (e) => {
  if (!pointers.has(e.pointerId)) {
    if (e.pointerType === "mouse") queueMove(e.clientX, e.clientY);
    return;
  }
  pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
  if (e.pointerType === "mouse") { queueMove(e.clientX, e.clientY); return; }
  const g = gesture;
  if (!g) return;
  if (g.mode === "pending" && Math.hypot(e.clientX - g.startX, e.clientY - g.startY) > 10) {
    clearTimeout(g.timer);
    g.mode = "drag";
    sendPointer("down", g.startX, g.startY);
  }
  if (g.mode === "drag") queueMove(e.clientX, e.clientY);
  if (g.mode === "scroll") {
    const c = centroid();
    const scale = (window.devicePixelRatio || 1) * 1.5;
    send({ t: "wheel", dx: Math.round((c.x - g.last.x) * scale), dy: Math.round((c.y - g.last.y) * scale), ...norm(c.x, c.y) });
    g.last = c;
  }
});

function endPointer(e, cancelled) {
  if (!pointers.has(e.pointerId)) return;
  pointers.delete(e.pointerId);
  if (e.pointerType === "mouse") {
    sendPointer(cancelled ? "cancel" : "up", e.clientX, e.clientY, e.button === 2 ? 2 : 0);
    return;
  }
  const g = gesture;
  if (!g) return;
  if (pointers.size === 0) {
    clearTimeout(g.timer);
    if (cancelled) send({ t: "p", k: "cancel" });
    else if (g.mode === "pending") {
      sendPointer("down", g.startX, g.startY); // tap = click
      sendPointer("up", g.startX, g.startY);
    } else if (g.mode === "drag") {
      pendingMove = null;
      sendPointer("up", e.clientX, e.clientY);
    }
    gesture = null;
  } else if (g.mode === "scroll") {
    g.last = centroid();
  }
}

touch.addEventListener("pointerup", (e) => endPointer(e, false));
touch.addEventListener("pointercancel", (e) => endPointer(e, true));
touch.addEventListener("contextmenu", (e) => e.preventDefault());
touch.addEventListener("wheel", (e) => {
  e.preventDefault();
  send({ t: "wheel", dx: Math.round(-e.deltaX), dy: Math.round(-e.deltaY), ...norm(e.clientX, e.clientY) });
}, { passive: false });

// ---------- Keyboard ----------

const kbd = $("kbd");
kbd.addEventListener("beforeinput", (e) => {
  e.preventDefault();
  if (e.inputType === "insertText" && e.data) send({ t: "text", s: e.data });
  else if (e.inputType === "deleteContentBackward") send({ t: "key", k: "Backspace" });
  else if (e.inputType === "insertLineBreak" || e.inputType === "insertParagraph") send({ t: "key", k: "Enter" });
});
kbd.addEventListener("keydown", (e) => {
  const special = ["Enter", "Tab", "Escape", "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Backspace", "Delete", "Home", "End", "PageUp", "PageDown"];
  if (special.includes(e.key)) {
    e.preventDefault();
    send({ t: "key", k: e.key });
  }
});

// ---------- Toolbar ----------

let toolbarTimer = 0;
function showToolbar() {
  const tb = $("toolbar");
  tb.classList.remove("faded");
  clearTimeout(toolbarTimer);
  toolbarTimer = setTimeout(() => tb.classList.add("faded"), 4000);
}

const SIZES = ["normal", "large", "larger"];
const SIZE_LABEL = { normal: "Normal", large: "Large", larger: "Larger" };

function updateButtons() {
  const a = $("btn-audio");
  a.textContent = state.audioOn ? "Sound on" : "Sound off";
  a.classList.toggle("on", state.audioOn);
  $("btn-quality").textContent = state.quality === "motion" ? "Motion" : "Detail";
  $("btn-size").textContent = "Text: " + SIZE_LABEL[state.size];
}

$("toolbar").addEventListener("click", (e) => {
  const act = e.target.dataset && e.target.dataset.act;
  if (!act) return;
  showToolbar();
  if (act === "audio") setAudio(!state.audioOn);
  if (act === "quality") {
    state.quality = state.quality === "motion" ? "detail" : "motion";
    localStorage.setItem("tesmac.quality", state.quality);
    send({ t: "q", v: state.quality });
  }
  if (act === "size") {
    state.size = SIZES[(SIZES.indexOf(state.size) + 1) % SIZES.length];
    localStorage.setItem("tesmac.size", state.size);
    send({ t: "size", v: state.size });
  }
  if (act === "keyboard") kbd.focus();
  if (act === "fullscreen") {
    const el = document.documentElement;
    if (!document.fullscreenElement && el.requestFullscreen) el.requestFullscreen().catch(() => {});
    else if (document.exitFullscreen) document.exitFullscreen().catch(() => {});
  }
  updateButtons();
});
$("handle").addEventListener("click", showToolbar);

let bannerTimer = 0;
function banner(text, ms) {
  const b = $("banner");
  clearTimeout(bannerTimer);
  b.textContent = text;
  b.classList.toggle("hidden", !text);
  if (text && ms) bannerTimer = setTimeout(() => b.classList.add("hidden"), ms);
}

// Report the car's screen size again after a resize or fullscreen change, so the Mac matches it.
let resizeTimer = 0;
window.addEventListener("resize", () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => {
    if (state.authed) send({ t: "view", ...viewportPixels() });
  }, 800);
});

setInterval(() => {
  if (!state.authed) return;
  const mode = state.jpegMode ? "image" : "video";
  $("stats").textContent = `${state.frames} fps ${mode}`;
  state.frames = 0;
}, 1000);

buildKeypad();
if (state.pin.length === 4) connect();
