// Exercise the schedules and animations used by the live demos without matching source text.
module.exports = async function timingProbes(page) {
  return page.evaluate(async () => {
    const results = {};
    const scene = displays.hero;
    const realTimeout = window.setTimeout;
    const now = Date.now;
    const queue = new Map();
    let id = -1;
    const realClear = window.clearTimeout;
    window.setTimeout = (callback, delay) => {
      queue.set(--id, { callback, delay });
      return id;
    };
    window.clearTimeout = handle => {
      if (handle < 0) queue.delete(handle);
      else realClear(handle);
    };
    const runTimer = handle => {
      const entry = queue.get(handle);
      if (entry) {
        queue.delete(handle);
        entry.callback();
        return entry.delay;
      }
      return null;
    };

    try {
      const event = (type, target, options) => target.dispatchEvent(new PointerEvent(type, {
        bubbles: true, pointerType: 'mouse', pointerId: 1, ...options,
      }));
      const previews = [['hero','browser'], ['taskbar','browser'], ['switcher','browser'], ['zones','notes']];
      results.previews = previews.map(([name, app]) => {
        const demo = displays[name];
        demo.closePreview();
        const icon = demo.nativeBar.querySelector('[data-app=' + app + ']');
        event('pointerover', icon);
        const open = runTimer(demo.previewOpen);
        const card = [...demo.previewPanel.querySelectorAll('.peek-card')].find(node =>
          !demo.windows.find(window => window.id === node.dataset.peek).minimized);
        if (!card || demo.previewPanel.hidden) return [open, false];
        event('pointerover', card);
        const peek = runTimer(demo.peekTimer);
        const peeked = demo.peekId === card.dataset.peek;
        event('pointerout', card, {relatedTarget: icon});
        const restore = runTimer(demo.peekTimer);
        const restored = !demo.peekId;
        // Move sideways within the bar, which must still start the close timer.
        event('pointerout', icon, {relatedTarget: demo.nativeBar.querySelector('.bar-spacer')});
        const close = runTimer(demo.previewClose);
        return [open, peek, peeked, restore, restored, close, demo.previewPanel.hidden];
      });

      scene.showZones(0);
      scene.expandPicker();
      scene.startDwell(scene.zonePicker.querySelector('.zone-option[data-value="1"]'));
      const dwell = runTimer(scene.dwell);
      const swap = [...queue].find(([, entry]) => entry.delay === 150);
      results.zones = [dwell, scene.zoneLayout, scene.zoneOverlay.hasAttribute('data-swap'),
        runTimer(swap?.[0]), scene.zoneOverlay.hasAttribute('data-swap')];
      scene.hideZones();

      // Freeze the date while a meeting changes from future to past.
      const start = now();
      Date.now = () => start;
      scene.events = [{ ...scene.events[0], start: new Date(start - 30_000), end: new Date(start + 30_000) }];
      scene.openPanel('calendar');
      const agenda = () => scene.flyout.querySelector('.calendar-agenda').innerHTML;
      const initial = agenda();
      results.agenda = [29999, 30000, 59999, 60000].map(offset => {
        Date.now = () => start + offset;
        scene.updateClock();
        return agenda() !== initial;
      });
      scene.closePanel();

      scene.openPanel('claude-codex');
      results.quotaTracks = [...scene.flyout.querySelectorAll('.quota-window')].map(node => [
        parseInt(node.querySelector('strong').textContent, 10),
        node.querySelector('.native-track').style.getPropertyValue('--fill'),
      ]);
      scene.closePanel();

      scene.nativeBar.querySelector('.bar-start').click();
      results.callout = [scene.callout.node.dataset.kind === 'message', runTimer(scene.callout.timer), scene.callout.node.dataset.kind !== 'message'];

      // Sample the actual animation timing of the reflowed and released nodes.
      scene.openPanel('more');
      const center = node => {
        const bounds = node.getBoundingClientRect();
        return {clientX: bounds.x + bounds.width / 2, clientY: bounds.y + bounds.height / 2};
      };
      const drag = (node, peer) => {
        event('pointerdown', node, {buttons: 1, ...center(node)});
        event('pointermove', node, {buttons: 1, ...center(peer)});
        const reflow = peer.getAnimations().find(animation => animation.effect.getKeyframes()[0].transform);
        const existing = new Set(queue.keys());
        event('pointerup', node, center(peer));
        const settle = node.getAnimations().find(animation => animation.effect.getKeyframes()[0].translate);
        const retire = [...queue].find(([handle, entry]) => !existing.has(handle) && entry.delay > 0);
        return [reflow?.effect.getTiming().duration, settle?.effect.getTiming().duration,
          node.hasAttribute('data-lift'), runTimer(retire?.[0]), node.hasAttribute('data-lift')];
      };
      results.drags = [
        drag(...scene.flyout.querySelectorAll('.more-grid .tray-face:not([data-face=join])')),
        drag(...scene.nativeBar.querySelectorAll('.bar-app')),
      ];

      const taskbar = displays.taskbar;
      const borderWidth = taskbar.root.offsetWidth - taskbar.root.clientWidth;
      results.compactApps = [389, 390].map(width => {
        taskbar.root.style.width = width + borderWidth + 'px';
        taskbar.resize();
        return [taskbar.root.clientWidth, [...taskbar.nativeBar.querySelectorAll('.bar-app')]
          .map(node => node.dataset.app)];
      });
    } finally {
      window.setTimeout = realTimeout;
      window.clearTimeout = realClear;
      Date.now = now;
    }

    // Read the actual animation keyframes and timing without waiting for full playback.
    results.moves = [];
    for (const distance of [100, 500]) {
      const pointer = document.querySelector('.hero-stage > .tour-pointer');
      const guide = new Tour(scene, pointer);
      const playing = [];
      const nativeAnimate = pointer.animate;
      pointer.animate = function (frames, timing) {
        playing.push({ frames, timing });
        return nativeAnimate.call(this, frames, timing);
      };
      try {
        pointer.hidden = true;
        guide.paint(0, 0, 'arrow');
        const move = guide.move(() => ({ x: distance, y: 0 }), 'arrow');
        guide.abort.abort();
        await move.catch(error => { if (error.name !== 'AbortError') throw error; });
        const { frames, timing } = playing[0];
        results.moves.push({
          duration: timing.duration,
          easing: timing.easing,
          offsets: frames.map(frame => frame.offset),
          positions: frames.map(frame => parseFloat(frame.translate)),
        });
      } finally {
        delete pointer.animate;
      }
    }
    return results;
  });
};
