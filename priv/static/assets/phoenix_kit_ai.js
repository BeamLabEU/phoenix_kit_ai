// phoenix_kit_ai's LiveView JS hook bundle. Wired into the host's
// LiveSocket via `PhoenixKitAI.js_sources/0` -> folded into
// `window.PhoenixKitHooks` by the `:phoenix_kit_js_sources` compiler (see
// PhoenixKit.Module.js_sources/0 docs). Hook names are prefixed to stay
// unique across every module's bundle.
window.PhoenixKitAIHooks = (function () {
  // Must match PhoenixKitAI.Realtime.Session's `sample_rate` (currently
  // hardcoded to 24_000 in lib/phoenix_kit_ai/web/live_voice.ex) and the
  // `codec: "pcm"` it requests from Xai.Realtime.connect_tts/1 — xAI's
  // realtime PCM is 16-bit signed little-endian, mono, matching the
  // convention used by comparable streaming TTS/voice APIs.
  const SAMPLE_RATE = 24000;

  // Streams base64-encoded 16-bit PCM chunks (pushed via the
  // "xai-audio-chunk" event) into a running AudioContext, scheduling each
  // chunk back-to-back for gapless playback. Raw PCM + Web Audio scheduling
  // is used instead of MediaSource + a compressed codec (e.g. mp3) because
  // MediaSource's incremental-append support for compressed formats is
  // unreliable across browsers, while scheduling PCM buffers needs no
  // format-specific demuxing at all.
  //
  // This hook also renders its own status line (chunk counts, AudioContext
  // state) directly into its otherwise-empty div (`phx-update="ignore"`, so
  // LiveView never fights it for control of this content) — audio played
  // via the Web Audio API has no visible player at all, so without this
  // there's no way to tell "silently not working" apart from "actually
  // playing" short of trusting your ears.
  const XaiVoiceStream = {
    mounted() {
      this.audioContext = null;
      this.nextStartTime = 0;
      this.chunksReceived = 0;
      this.chunksScheduled = 0;

      // Browser autoplay policy requires the AudioContext to be created
      // (or at least resumed) synchronously inside a real user-gesture
      // handler — audio chunks arrive later, asynchronously, via
      // push_event over the LiveView socket, which does NOT count as a
      // gesture. Without this, the context is silently created
      // `suspended` on first chunk arrival and nothing ever plays: no
      // error, no console warning, just silence. `this.el` is this
      // hook's own div, not the Connect/Speak buttons elsewhere in the
      // form, so listen document-wide for the first click instead.
      //
      // iOS Safari specifically has historically needed more than
      // `resume()` — actually playing a sound synchronously within the
      // gesture is the standard WebKit unlock technique (same trick
      // Howler.js/Tone.js use). Harmless no-op everywhere else.
      this._unlockAudio = () => {
        const context = this.ensureContext();
        context.resume();
        this.playSilentBuffer(context);
      };
      document.addEventListener("click", this._unlockAudio, { once: true });

      this.handleEvent("xai-audio-chunk", ({ data }) => {
        this.chunksReceived += 1;
        this.enqueueChunk(data);
        this.renderStatus();
      });

      this.renderStatus();
    },

    destroyed() {
      document.removeEventListener("click", this._unlockAudio);

      if (this.audioContext) {
        this.audioContext.close();
      }
    },

    ensureContext() {
      if (!this.audioContext) {
        const Ctx = window.AudioContext || window.webkitAudioContext;
        this.audioContext = new Ctx({ sampleRate: SAMPLE_RATE });
        this.nextStartTime = this.audioContext.currentTime;
        this.audioContext.onstatechange = () => this.renderStatus();
      }

      return this.audioContext;
    },

    enqueueChunk(base64Data) {
      const context = this.ensureContext();

      // Defensive resume — covers e.g. a browser re-suspending the
      // context after the tab was backgrounded between chunks. A no-op
      // (resolved immediately) when already running.
      if (context.state !== "running") {
        context.resume();
      }

      const pcm16 = base64ToInt16Array(base64Data);
      if (pcm16.length === 0) return;

      const buffer = context.createBuffer(1, pcm16.length, SAMPLE_RATE);
      const channel = buffer.getChannelData(0);
      for (let i = 0; i < pcm16.length; i++) {
        channel[i] = pcm16[i] / 32768;
      }

      const source = context.createBufferSource();
      source.buffer = buffer;
      source.connect(context.destination);

      // Schedule back-to-back rather than "now" — chunks can arrive
      // faster than they play, and starting each one immediately would
      // overlap/garble audio instead of queuing it.
      const startAt = Math.max(this.nextStartTime, context.currentTime);
      source.start(startAt);
      this.nextStartTime = startAt + buffer.duration;
      this.chunksScheduled += 1;

      source.onended = () => this.renderStatus();
    },

    // The actual WebKit/iOS unlock: a zero-length buffer played
    // synchronously within the user gesture. `resume()` alone has
    // historically not been reliable on iOS Safari for unlocking audio
    // that gets scheduled later, asynchronously.
    playSilentBuffer(context) {
      const buffer = context.createBuffer(1, 1, context.sampleRate);
      const source = context.createBufferSource();
      source.buffer = buffer;
      source.connect(context.destination);
      source.start(0);
    },

    // Plays a short 440Hz tone directly via Web Audio, with no dependency
    // on xAI at all — isolates "is Web Audio output broken on this
    // browser/device" (wrong output device, muted tab, OS-level block)
    // from "is the xAI realtime pipeline broken."
    playTestTone() {
      const context = this.ensureContext();
      context.resume();

      const osc = context.createOscillator();
      const gain = context.createGain();
      osc.frequency.value = 440;
      gain.gain.value = 0.2;
      osc.connect(gain);
      gain.connect(context.destination);
      osc.start();
      osc.stop(context.currentTime + 0.3);
    },

    renderStatus() {
      const state = this.audioContext ? this.audioContext.state : "not created yet";

      this.el.innerHTML =
        '<div class="flex items-center gap-3 text-xs text-base-content/60 mt-2">' +
        "<span>Audio context: <strong>" +
        state +
        "</strong></span>" +
        "<span>Chunks: " +
        this.chunksReceived +
        " received / " +
        this.chunksScheduled +
        " scheduled</span>" +
        '<button type="button" data-role="test-tone" class="btn btn-xs btn-outline">Test speaker</button>' +
        "</div>";

      this.el.querySelector('[data-role="test-tone"]').addEventListener("click", () => {
        this.playTestTone();
      });
    },
  };

  // Endpoint form — manual model-ID entry, shown whether or not model
  // discovery returned a list. Stamps the input's current value onto the sibling
  // submit button's `phx-value-model` just before LiveView reads the click.
  // A hook rather than an `onclick="..."` attribute because inline event
  // handlers mix imperative DOM with LV events and trip strict-CSP setups.
  const PhoenixKitAIManualModelInput = {
    mounted() {
      this.sync = () => this.stampModel();
      this.el.addEventListener("input", this.sync);
      this.stampModel();
    },

    // The button is re-resolved on every patch, never cached across one. It is
    // a sibling, so a patch can replace it while leaving this input (and this
    // hook) in place; a reference captured at mount would then stamp
    // phx-value-model onto a detached node and the click would submit the
    // stale value. Re-stamping here also covers a server-set input value,
    // which fires no "input" event.
    updated() {
      this.stampModel();
    },

    stampModel() {
      const button = this.el.closest(".join")?.querySelector("[data-manual-model-submit]");
      if (button) button.setAttribute("phx-value-model", this.el.value);
    },

    destroyed() {
      if (this.sync) {
        this.el.removeEventListener("input", this.sync);
      }
    },
  };

  // Endpoint form — client-side filter over the model grid. Scopes to the
  // grid referenced by `data-grid-id`; toggles `display: none` on cards whose
  // `data-search-text` doesn't contain the query, so no LV round-trip per
  // keystroke.
  const PhoenixKitAIModelGridSearch = {
    mounted() {
      this.handler = () => this.applyFilter();
      this.el.addEventListener("input", this.handler);
      this.applyFilter();
      this.watchGrid();
    },

    // A patch that leaves the input alone does not call updated() here, and
    // the filter lives in inline `style.display` on the CARDS -- so cards
    // arriving from a discovery round-trip render visible under a query that
    // is still typed in the box, and morphdom resets the style on any card it
    // re-renders. The observer is what makes the filter survive that; watching
    // childList only means applyFilter's own style writes (attribute
    // mutations) cannot re-trigger it.
    watchGrid() {
      const grid = this.grid();
      if (!grid || typeof MutationObserver !== "function") return;

      this.observer = new MutationObserver(() => this.applyFilter());
      this.observer.observe(grid, { childList: true, subtree: true });
    },

    updated() {
      this.applyFilter();
    },

    grid() {
      return document.getElementById(this.el.dataset.gridId);
    },

    applyFilter() {
      const grid = this.grid();
      if (!grid) return;

      const query = (this.el.value || "").toLowerCase().trim();

      grid.querySelectorAll("button[data-search-text]").forEach((card) => {
        const text = card.getAttribute("data-search-text") || "";
        card.style.display = query === "" || text.indexOf(query) !== -1 ? "" : "none";
      });
    },

    destroyed() {
      this.el.removeEventListener("input", this.handler);
      if (this.observer) this.observer.disconnect();
    },
  };

  // Playground — scrolls the freshly-rendered skeleton / error / response
  // card into view. Those elements carry
  // `phx-mounted={JS.dispatch("phx:scroll-into-view", to: "#…")}`, which
  // dispatches a bubbling CustomEvent on the element itself, so one listener
  // on their common container (`#playground-response`) covers all three and
  // `event.target` is the element to scroll to.
  //
  // Scoped to `this.el` rather than `document`: a document-level listener
  // added in `mounted()` would leak one live handler per LiveView mount,
  // since nothing ever removes it. `mounted()` runs before any `phx-mounted`
  // binding in the same patch (LiveView's `execNewMounted` adds hooks first),
  // so a child dispatching on join still finds this listener bound.
  const PhoenixKitAIScrollIntoView = {
    mounted() {
      this.onScrollIntoView = (event) => {
        const target = event.target;
        if (target && typeof target.scrollIntoView === "function") {
          target.scrollIntoView({ behavior: "smooth", block: "start" });
        }
      };
      this.el.addEventListener("phx:scroll-into-view", this.onScrollIntoView);
    },

    destroyed() {
      this.el.removeEventListener("phx:scroll-into-view", this.onScrollIntoView);
    },
  };

  // Where `Dictate`'s words go in the field named by its `into`. A plain
  // `<input>` strips a newline from its value, which would run the words
  // together, so it gets a space. A field with no selection (`type="email"`
  // and the like) has no cursor to write at.
  function putDictated(field, mode, text) {
    const value = field.value;
    if (mode === "replace" || value === "") {
      field.value = text;
    } else if (mode === "at_cursor" && field.selectionStart !== null) {
      const start = field.selectionStart;
      const end = field.selectionEnd;
      const before = start > 0 && !/\s/.test(value[start - 1]) ? " " : "";
      const after = end < value.length && !/\s/.test(value[end]) ? " " : "";
      field.setRangeText(before + text + after, start, end, "end");
    } else {
      const gap = /\s$/.test(value) ? "" : field.tagName === "TEXTAREA" ? "\n" : " ";
      field.value = value + gap + text;
    }
  }

  // Sits on `Dictate`'s root when it has an `into`. `input` is the event the
  // form's `phx-change` listens for, so the words count as typed.
  const PhoenixKitAIDictate = {
    mounted() {
      this.handleEvent(`phoenix_kit_ai:dictated:${this.el.id}`, ({ into, mode, text }) => {
        const field = document.getElementById(into);
        if (!field) {
          console.error(`[PhoenixKitAIDictate] no element with the id "${into}"`);
          return;
        }
        putDictated(field, mode, text);
        field.dispatchEvent(new Event("input", { bubbles: true }));
      });
    },
  };


  // Drawing on an image before it is sent (the Lab's Compare tab): boxes,
  // arrows and a pen in a few colours, undo and clear. The image comes in
  // `data-src` as a data URL (no cross-origin canvas taint); the marked copy
  // goes back as a data URL in "markup_save". Everything inside is the
  // hook's own (`phx-update="ignore"`).
  const PhoenixKitAIImageMarkup = {
    mounted() {
      this.shapes = [];
      this.tool = "box";
      this.color = "#ef4444";
      this.drawing = null;
      this.build();
      this.img = new Image();
      this.img.onload = () => this.fit();
      this.img.src = this.el.dataset.src;
    },

    build() {
      const bar = document.createElement("div");
      bar.className = "flex flex-wrap items-center gap-2 mb-2";
      const tools = [["box", this.el.dataset.labelBox || "Box"], ["arrow", this.el.dataset.labelArrow || "Arrow"], ["pen", this.el.dataset.labelPen || "Pen"]];
      this.toolButtons = tools.map(([tool, label]) => {
        const b = document.createElement("button");
        b.type = "button";
        b.textContent = label;
        b.className = "btn btn-sm";
        b.addEventListener("click", () => { this.tool = tool; this.paintBar(); });
        b.dataset.tool = tool;
        bar.appendChild(b);
        return b;
      });
      const colors = ["#ef4444", "#facc15", "#22c55e", "#3b82f6", "#ffffff"];
      this.colorButtons = colors.map((c) => {
        const b = document.createElement("button");
        b.type = "button";
        b.className = "w-6 h-6 rounded-full border-2";
        b.style.background = c;
        b.setAttribute("aria-label", c);
        b.addEventListener("click", () => { this.color = c; this.paintBar(); });
        b.dataset.color = c;
        bar.appendChild(b);
        return b;
      });
      const undo = document.createElement("button");
      undo.type = "button";
      undo.className = "btn btn-sm btn-ghost";
      undo.textContent = this.el.dataset.labelUndo || "Undo";
      undo.addEventListener("click", () => { this.shapes.pop(); this.draw(); });
      const clear = document.createElement("button");
      clear.type = "button";
      clear.className = "btn btn-sm btn-ghost";
      clear.textContent = this.el.dataset.labelClear || "Clear";
      clear.addEventListener("click", () => { this.shapes = []; this.draw(); });
      const save = document.createElement("button");
      save.type = "button";
      save.className = "btn btn-sm btn-primary ml-auto";
      save.textContent = this.el.dataset.labelSave || "Use the marked copy";
      save.addEventListener("click", () => this.save());
      bar.append(undo, clear, save);

      this.canvas = document.createElement("canvas");
      this.canvas.className = "max-w-full rounded border border-base-300 cursor-crosshair touch-none";
      this.ctx = this.canvas.getContext("2d");
      this.el.append(bar, this.canvas);

      this.canvas.addEventListener("pointerdown", (e) => this.down(e));
      this.canvas.addEventListener("pointermove", (e) => this.move(e));
      this.canvas.addEventListener("pointerup", (e) => this.up(e));
      this.canvas.addEventListener("pointercancel", () => { this.drawing = null; this.draw(); });
      this.paintBar();
    },

    paintBar() {
      this.toolButtons.forEach((b) => b.classList.toggle("btn-active", b.dataset.tool === this.tool));
      this.colorButtons.forEach((b) => b.classList.toggle("border-base-content", b.dataset.color === this.color));
    },

    // At most 2048 px on the long side: enough to read, small to send.
    fit() {
      const max = 2048;
      const scale = Math.min(1, max / Math.max(this.img.naturalWidth, this.img.naturalHeight));
      this.canvas.width = Math.round(this.img.naturalWidth * scale);
      this.canvas.height = Math.round(this.img.naturalHeight * scale);
      this.line = Math.max(3, Math.round(Math.max(this.canvas.width, this.canvas.height) / 250));
      // Shown as large as the dialog allows, small images included.
      const ratio = this.canvas.width / this.canvas.height;
      const width = Math.min(this.el.clientWidth || 800, window.innerHeight * 0.7 * ratio);
      this.canvas.style.width = Math.round(width) + "px";
      this.canvas.style.height = Math.round(width / ratio) + "px";
      this.draw();
    },

    point(e) {
      const r = this.canvas.getBoundingClientRect();
      return [(e.clientX - r.left) * (this.canvas.width / r.width), (e.clientY - r.top) * (this.canvas.height / r.height)];
    },

    down(e) {
      this.canvas.setPointerCapture(e.pointerId);
      const p = this.point(e);
      this.drawing = { tool: this.tool, color: this.color, points: [p, p] };
    },

    move(e) {
      if (!this.drawing) return;
      const p = this.point(e);
      if (this.drawing.tool === "pen") this.drawing.points.push(p);
      else this.drawing.points[1] = p;
      this.draw();
    },

    up() {
      if (!this.drawing) return;
      const [a, b] = [this.drawing.points[0], this.drawing.points[this.drawing.points.length - 1]];
      if (this.drawing.tool === "pen" || Math.hypot(b[0] - a[0], b[1] - a[1]) > 4) this.shapes.push(this.drawing);
      this.drawing = null;
      this.draw();
    },

    draw() {
      const ctx = this.ctx;
      if (!this.img.complete || !this.canvas.width) return;
      ctx.drawImage(this.img, 0, 0, this.canvas.width, this.canvas.height);
      const all = this.drawing ? this.shapes.concat([this.drawing]) : this.shapes;
      all.forEach((s) => this.shape(ctx, s));
    },

    shape(ctx, s) {
      ctx.strokeStyle = s.color;
      ctx.fillStyle = s.color;
      ctx.lineWidth = this.line;
      ctx.lineCap = "round";
      ctx.lineJoin = "round";
      const [a, b] = [s.points[0], s.points[s.points.length - 1]];
      if (s.tool === "box") {
        ctx.strokeRect(Math.min(a[0], b[0]), Math.min(a[1], b[1]), Math.abs(b[0] - a[0]), Math.abs(b[1] - a[1]));
      } else if (s.tool === "arrow") {
        ctx.beginPath();
        ctx.moveTo(a[0], a[1]);
        ctx.lineTo(b[0], b[1]);
        ctx.stroke();
        const angle = Math.atan2(b[1] - a[1], b[0] - a[0]);
        const head = this.line * 5;
        ctx.beginPath();
        ctx.moveTo(b[0], b[1]);
        ctx.lineTo(b[0] - head * Math.cos(angle - Math.PI / 6), b[1] - head * Math.sin(angle - Math.PI / 6));
        ctx.lineTo(b[0] - head * Math.cos(angle + Math.PI / 6), b[1] - head * Math.sin(angle + Math.PI / 6));
        ctx.closePath();
        ctx.fill();
      } else {
        ctx.beginPath();
        s.points.forEach(([x, y], i) => (i ? ctx.lineTo(x, y) : ctx.moveTo(x, y)));
        ctx.stroke();
      }
    },

    save() {
      if (!this.canvas.width) return;
      const type = this.el.dataset.type === "image/png" ? "image/png" : "image/jpeg";
      this.pushEvent("markup_save", { data: this.canvas.toDataURL(type, 0.92) });
    },
  };

  function base64ToInt16Array(base64Data) {
    const binary = atob(base64Data);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    // Int16Array requires an even byte length and 2-byte alignment;
    // Uint8Array.buffer is freshly allocated here, so both hold.
    return new Int16Array(bytes.buffer);
  }

  return {
    XaiVoiceStream,
    PhoenixKitAIManualModelInput,
    PhoenixKitAIModelGridSearch,
    PhoenixKitAIScrollIntoView,
    PhoenixKitAIDictate,
    PhoenixKitAIImageMarkup,
  };
})();
