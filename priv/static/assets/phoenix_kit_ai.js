// phoenix_kit_ai's LiveView JS hook bundle. Wired into the host's
// LiveSocket via `PhoenixKitAI.js_sources/0` -> folded into
// `window.PhoenixKitHooks` by the `:phoenix_kit_js_sources` compiler (see
// PhoenixKit.Module.js_sources/0 docs). Hook names are prefixed to stay
// unique across every module's bundle.
window.PhoenixKitAIHooks = (function () {
  // xAI's voice agent speaks and listens in 24 kHz 16-bit mono PCM
  // (PhoenixKitAI.Realtime.Talk's session.update asks for that).
  const SAMPLE_RATE = 24000;
  // Microphone audio goes up in pieces of about 100 ms.
  const PIECE_SAMPLES = 2400;

  // A live voice call (PhoenixKitAI.Web.LiveTalk). The page renders the
  // Start / End buttons ([data-talk-start] / [data-talk-stop]); this hook
  // handles their clicks, because the microphone and the AudioContext both
  // need a user gesture. Start opens the microphone (echo cancellation on,
  // so the agent does not hear itself) and pushes "start"; once the server
  // says "talk-ready" the microphone streams as "audio" pieces. The agent's
  // "talk-audio" pieces are scheduled back to back on the AudioContext;
  // "talk-interrupt" (the person spoke over it) stops what is queued, and
  // "talk-stopped" ends everything. The capture runs at the context's own
  // rate and is resampled here (a context forced to 24 kHz cannot take a
  // microphone in Firefox).
  const PhoenixKitAILiveTalk = {
    mounted() {
      this.sources = [];
      this.nextStartTime = 0;
      this.sending = false;
      this.pending = [];
      this.pendingLength = 0;

      this._onClick = (e) => {
        if (e.target.closest("[data-talk-start]")) {
          e.preventDefault();
          this.start();
        } else if (e.target.closest("[data-talk-stop]")) {
          e.preventDefault();
          this.stop();
          this.pushEvent("stop", {});
        }
      };
      this.el.addEventListener("click", this._onClick);

      this.handleEvent("talk-ready", () => {
        this.sending = true;
      });
      this.handleEvent("talk-audio", ({ data }) => this.play(data));
      this.handleEvent("talk-interrupt", () => this.silence());
      this.handleEvent("talk-stopped", () => this.stop());
    },

    // The call ends with the page's process, whether or not the page comes
    // back: the microphone must not stay on, nor block the next Start.
    disconnected() {
      this.stop();
    },

    destroyed() {
      this.gone = true;
      this.el.removeEventListener("click", this._onClick);
      this.stop();
      if (this.context) this.context.close();
    },

    ensureContext() {
      if (!this.context) {
        const Ctx = window.AudioContext || window.webkitAudioContext;
        this.context = new Ctx();
        this.nextStartTime = this.context.currentTime;
      }
      if (this.context.state !== "running") this.context.resume();
      return this.context;
    },

    async start() {
      // One microphone at a time: a second click while the browser is still
      // asking would open another stream that nothing ever stops.
      if (this.starting || this.stream) return;
      this.starting = true;
      const context = this.ensureContext();
      let stream;

      try {
        stream = await navigator.mediaDevices.getUserMedia({
          audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 },
        });
      } catch (err) {
        if (!this.gone) this.pushEvent("mic_error", { name: (err && err.name) || "Error" });
        return;
      } finally {
        this.starting = false;
      }

      // Allowed after the page was left: the microphone must not stay on.
      if (this.gone) {
        stream.getTracks().forEach((t) => t.stop());
        return;
      }

      this.stream = stream;
      this.source = context.createMediaStreamSource(this.stream);
      // ScriptProcessorNode is deprecated but works everywhere without a
      // separate worklet file (which a strict CSP would have to allow).
      this.processor = context.createScriptProcessor(4096, 1, 1);
      this.mute = context.createGain();
      this.mute.gain.value = 0;
      this.processor.onaudioprocess = (e) => this.capture(e.inputBuffer.getChannelData(0), context.sampleRate);
      this.source.connect(this.processor);
      this.processor.connect(this.mute);
      this.mute.connect(context.destination);

      this.pushEvent("start", {});
    },

    stop() {
      this.sending = false;
      this.pending = [];
      this.pendingLength = 0;
      if (this.processor) {
        this.processor.onaudioprocess = null;
        this.processor.disconnect();
        this.processor = null;
      }
      if (this.source) {
        this.source.disconnect();
        this.source = null;
      }
      if (this.mute) {
        this.mute.disconnect();
        this.mute = null;
      }
      if (this.stream) {
        this.stream.getTracks().forEach((t) => t.stop());
        this.stream = null;
      }
      this.silence();
    },

    capture(input, rate) {
      if (!this.sending) return;
      const samples = resample(input, rate, SAMPLE_RATE);
      this.pending.push(samples);
      this.pendingLength += samples.length;

      if (this.pendingLength >= PIECE_SAMPLES) {
        const joined = new Float32Array(this.pendingLength);
        let offset = 0;
        for (const part of this.pending) {
          joined.set(part, offset);
          offset += part.length;
        }
        this.pending = [];
        this.pendingLength = 0;
        this.pushEvent("audio", { data: floatToBase64Pcm16(joined) });
      }
    },

    play(base64Data) {
      const context = this.ensureContext();
      const pcm16 = base64ToInt16Array(base64Data);
      if (pcm16.length === 0) return;

      const buffer = context.createBuffer(1, pcm16.length, SAMPLE_RATE);
      const channel = buffer.getChannelData(0);
      for (let i = 0; i < pcm16.length; i++) channel[i] = pcm16[i] / 32768;

      const node = context.createBufferSource();
      node.buffer = buffer;
      node.connect(context.destination);
      const startAt = Math.max(this.nextStartTime, context.currentTime + 0.02);
      node.start(startAt);
      this.nextStartTime = startAt + buffer.duration;
      this.sources.push(node);
      node.onended = () => {
        this.sources = this.sources.filter((s) => s !== node);
        if (this.sources.length === 0) this.setState("listening");
      };
      this.setState("speaking");
    },

    // Stops the agent's queued speech (an interruption or the end).
    silence() {
      this.sources.forEach((s) => {
        try {
          s.stop();
        } catch (_e) {}
      });
      this.sources = [];
      if (this.context) this.nextStartTime = this.context.currentTime;
      this.setState("listening");
    },

    setState(state) {
      const label = this.el.querySelector("[data-talk-state]");
      if (!label) return;
      label.textContent = state === "speaking" ? this.el.dataset.labelSpeaking : this.el.dataset.labelListening;
    },
  };

  // Linear resampling of one channel to the target rate.
  function resample(input, fromRate, toRate) {
    if (fromRate === toRate) return Float32Array.from(input);
    const ratio = fromRate / toRate;
    const length = Math.floor(input.length / ratio);
    const out = new Float32Array(length);
    for (let i = 0; i < length; i++) {
      const pos = i * ratio;
      const j = Math.floor(pos);
      const frac = pos - j;
      const a = input[j];
      const b = j + 1 < input.length ? input[j + 1] : a;
      out[i] = a + (b - a) * frac;
    }
    return out;
  }

  // Float samples (-1..1) as base64 of 16-bit little-endian PCM.
  function floatToBase64Pcm16(samples) {
    const bytes = new Uint8Array(samples.length * 2);
    const view = new DataView(bytes.buffer);
    for (let i = 0; i < samples.length; i++) {
      const s = Math.max(-1, Math.min(1, samples[i]));
      view.setInt16(i * 2, s < 0 ? s * 0x8000 : s * 0x7fff, true);
    }
    let binary = "";
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(binary);
  }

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

  // A model box that is a dropdown and takes typed text: the wrapper names a
  // <datalist> (`data-options-from`, read each time the list opens, so a
  // change of endpoint or connection is seen), the input keeps any text,
  // and the list under it (server-rendered empty, `phx-update="ignore"`)
  // shows every model on open and narrows as one types. A pick writes the
  // input and fires its `input` event, so the form's phx-change sees it;
  // an input that sends on blur is blurred.
  const PhoenixKitAIModelCombo = {
    mounted() {
      this.input = () => this.el.querySelector("input[type=text]");
      this.list = () => this.el.querySelector("[data-combo-list]");
      this.active = -1;
      this.showAll = false;

      this.options = () => {
        const id = this.el.dataset.optionsFrom;
        const source = id ? document.getElementById(id) : null;
        if (!source) return [];
        return Array.from(source.querySelectorAll("option")).map((o) => ({
          id: o.value,
          label: (o.textContent || "").trim() || o.value,
        }));
      };

      this.render = () => {
        const list = this.list();
        if (!list) return;
        const q = this.showAll ? "" : (this.input().value || "").trim().toLowerCase();
        const all = this.options();
        const shown = (q ? all.filter((o) => o.id.toLowerCase().includes(q) || o.label.toLowerCase().includes(q)) : all).slice(0, 2000);
        list.replaceChildren();
        if (shown.length === 0) {
          const li = document.createElement("li");
          li.className = "menu-disabled";
          const span = document.createElement("span");
          span.className = "text-xs opacity-60";
          span.textContent = all.length === 0 ? (this.el.dataset.emptyText || "No list") : (this.el.dataset.noneText || "No match: the text is used as typed");
          li.appendChild(span);
          list.appendChild(li);
        }
        shown.forEach((o, i) => {
          const li = document.createElement("li");
          const a = document.createElement("a");
          a.dataset.value = o.id;
          if (i === this.active) a.className = "menu-active";
          const name = document.createElement("span");
          name.textContent = o.label;
          const id = document.createElement("span");
          id.className = "font-mono text-xs opacity-60";
          id.textContent = o.label === o.id ? "" : o.id;
          a.appendChild(name);
          if (id.textContent) a.appendChild(id);
          a.addEventListener("mousedown", (e) => {
            e.preventDefault();
            this.pick(o.id);
          });
          li.appendChild(a);
          list.appendChild(li);
        });
        this.shown = shown;
      };

      this.open = (all) => {
        const list = this.list();
        if (!list || this.input().disabled) return;
        this.showAll = !!all;
        this.active = -1;
        this.render();
        list.classList.remove("hidden");
      };
      this.close = () => {
        const list = this.list();
        if (list) list.classList.add("hidden");
      };
      this.isOpen = () => {
        const list = this.list();
        return list && !list.classList.contains("hidden");
      };
      this.pick = (value) => {
        const input = this.input();
        input.value = value;
        input.dispatchEvent(new Event("input", { bubbles: true }));
        this.close();
        if (input.getAttribute("phx-debounce") === "blur") input.blur();
      };

      this.onFocus = () => this.open(true);
      this.onInput = (e) => {
        if (e.isTrusted) this.open(false);
      };
      this.onBlur = () => setTimeout(this.close, 120);
      this.onKey = (e) => {
        if (!this.isOpen()) {
          if (e.key === "ArrowDown") this.open(true);
          return;
        }
        const n = (this.shown || []).length;
        if (e.key === "ArrowDown") {
          e.preventDefault();
          this.active = Math.min(n - 1, this.active + 1);
          this.render();
        } else if (e.key === "ArrowUp") {
          e.preventDefault();
          this.active = Math.max(0, this.active - 1);
          this.render();
        } else if (e.key === "Enter" && this.active >= 0 && this.shown[this.active]) {
          e.preventDefault();
          this.pick(this.shown[this.active].id);
        } else if (e.key === "Escape") {
          this.close();
        }
      };
      this.onToggle = (e) => {
        e.preventDefault();
        if (this.isOpen()) {
          this.close();
        } else {
          this.input().focus();
          this.open(true);
        }
      };

      const input = this.input();
      input.addEventListener("focus", this.onFocus);
      input.addEventListener("input", this.onInput);
      input.addEventListener("blur", this.onBlur);
      input.addEventListener("keydown", this.onKey);
      this.toggle = this.el.querySelector("[data-combo-toggle]");
      if (this.toggle) this.toggle.addEventListener("mousedown", this.onToggle);
      this.boundInput = input;
    },

    updated() {
      // A patch may replace the input: move the listeners to the new one.
      const input = this.input();
      if (input !== this.boundInput) {
        this.destroyed();
        this.mounted();
      }
    },

    destroyed() {
      const input = this.boundInput;
      if (input) {
        input.removeEventListener("focus", this.onFocus);
        input.removeEventListener("input", this.onInput);
        input.removeEventListener("blur", this.onBlur);
        input.removeEventListener("keydown", this.onKey);
      }
      if (this.toggle) this.toggle.removeEventListener("mousedown", this.onToggle);
    },
  };

  // A reply read aloud by the browser's own voice (speechSynthesis): free,
  // nothing sent anywhere. The button names the element holding the words
  // (`data-speak-from`, an id); a second click, or another reply's button,
  // stops it. A browser without speech synthesis hides the button.
  // Which button is speaking is kept here, not in its attributes: a patch of
  // the chat (a reply arriving) puts the server's `aria-pressed` back.
  let speaking = null;

  const PhoenixKitAISpeak = {
    mounted() {
      if (!("speechSynthesis" in window)) {
        this.el.hidden = true;
        return;
      }
      this.onClick = () => {
        const synth = window.speechSynthesis;
        const before = speaking && speaking.hook;
        speaking = null;
        synth.cancel();
        if (before) before.show();
        if (before === this) return;
        const from = document.getElementById(this.el.dataset.speakFrom);
        const text = from ? from.innerText.trim() : "";
        if (!text) return;
        const utterance = new SpeechSynthesisUtterance(text);
        utterance.lang = document.documentElement.lang || "en";
        const done = () => {
          // The end of an utterance another click has replaced says nothing.
          if (speaking && speaking.utterance === utterance) speaking = null;
          this.show();
        };
        utterance.onend = done;
        utterance.onerror = done;
        speaking = { hook: this, utterance };
        this.show();
        synth.speak(utterance);
      };
      this.el.addEventListener("click", this.onClick);
    },

    updated() {
      this.el.hidden = !("speechSynthesis" in window);
      this.show();
    },

    show() {
      const on = !!speaking && speaking.hook === this;
      this.el.toggleAttribute("data-pk-ai-speaking", on);
      this.el.setAttribute("aria-pressed", on ? "true" : "false");
    },

    destroyed() {
      if (this.onClick) this.el.removeEventListener("click", this.onClick);
      if (speaking && speaking.hook === this) {
        speaking = null;
        window.speechSynthesis.cancel();
      }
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
    PhoenixKitAILiveTalk,
    PhoenixKitAIManualModelInput,
    PhoenixKitAIModelGridSearch,
    PhoenixKitAIScrollIntoView,
    PhoenixKitAIDictate,
    PhoenixKitAIImageMarkup,
    PhoenixKitAISpeak,
    PhoenixKitAIModelCombo,
  };
})();
