#if canImport(CryptoKit) && canImport(Network)
extension WebApp {
    static let audioMeterJS = #"""
const audioPeakSegments = new Map(), audioPeakRequests = new Map();
const audioPeakSegmentSeconds = 4;

function clearAudioPeakCache() {
  for (const request of audioPeakRequests.values()) request.abort();
  audioPeakSegments.clear();
  audioPeakRequests.clear();
}

function audioPeaksAt(asset, input, time, requestIfMissing = true) {
  if (!Number.isFinite(time) || time < 0) return;
  const start = Math.floor(time / audioPeakSegmentSeconds) * audioPeakSegmentSeconds;
  const key = JSON.stringify([selectedProject, asset.id, asset.sourceRevision, asset.proxy?.etag, asset.posterRevision, input, start]);
  const now = Date.now();
  const cached = audioPeakSegments.get(key);
  if (cached?.peaks) {
    audioPeakSegments.delete(key);
    audioPeakSegments.set(key, cached);
    const index = Math.floor((time - cached.startSeconds) / cached.intervalSeconds + 0.00001);
    return { levels: cached.peaks[index] ?? Array(cached.channels).fill(0) };
  }
  if (cached?.retryAt > now) return { retryAt: cached.retryAt, unavailable: cached.unavailable };
  if (!requestIfMissing || audioPeakRequests.has(key) || audioPeakRequests.size >= 4) return;
  const url = '/v1/assets/' + encodeURIComponent(asset.id) + '/audio-peaks?' + queryString({at: start, input});
  const request = new AbortController();
  const timeout = setTimeout(() => request.abort(), 8000);
  audioPeakRequests.set(key, request);
  void api(url, {cache:'no-store', signal:request.signal}).then(async response => {
    if (response.status === 202) {
      const seconds = Number(response.headers.get('Retry-After'));
      return {retryAt: Date.now() + (Number.isFinite(seconds) && seconds > 0 ? Math.min(3, seconds) * 1000 : 1000)};
    }
    if (!response.ok) return {retryAt: Date.now() + 10000, unavailable: true};
    const data = await response.json();
    if (data.startSeconds !== start || !Number.isFinite(data.intervalSeconds) ||
        data.intervalSeconds <= 0 || data.intervalSeconds > 1 || !Number.isInteger(data.channels) ||
        data.channels < 1 || data.channels > 8 || !Array.isArray(data.peaks) || !data.peaks.length ||
        data.peaks.length > 100 || !data.peaks.every(row => Array.isArray(row) && row.length === data.channels &&
          row.every(level => Number.isFinite(level) && level >= 0 && level <= 1))) {
      return {retryAt: Date.now() + 10000, unavailable: true};
    }
    return data;
  }).catch(() => ({retryAt: Date.now() + 5000, unavailable: true})).then(entry => {
    if (audioPeakRequests.get(key) !== request) return;
    audioPeakSegments.delete(key);
    audioPeakSegments.set(key, entry);
    if (audioPeakSegments.size > 64) audioPeakSegments.delete(audioPeakSegments.keys().next().value);
  }).finally(() => {
    clearTimeout(timeout);
    if (audioPeakRequests.get(key) === request) audioPeakRequests.delete(key);
  });
}

function makeAudioMeter(channelCount) {
  const element = h('span', {class:'audio-meter', role:'img', 'aria-label':'Audio peak levels'});
  let channels = [];
  let hasReading = false;
  function setChannels(count) {
    if (channels.length === count) return;
    channels = Array.from({length:count}, (_, index) => {
      const meter = h('span', {class:'audio-meter-channel', 'aria-hidden':'true'},
        h('i', {class:'audio-meter-fill'}), h('i', {class:'audio-meter-peak'}),
        h('span', {class:'audio-meter-label'}, count === 2 ? ['L','R'][index] : String(index + 1)));
      return {meter, peak:0, holdUntil:0};
    });
    element.replaceChildren(...channels.map(channel => channel.meter));
  }
  function reset() {
    if (!hasReading) return;
    hasReading = false;
    for (const channel of channels) {
      channel.peak = 0;
      channel.holdUntil = 0;
      channel.meter.style.removeProperty('--meter-empty');
      channel.meter.style.removeProperty('--meter-peak');
      channel.meter.classList.remove('has-peak');
    }
  }
  function show(levels, hold) {
    setChannels(levels.length);
    hasReading = true;
    const now = performance.now();
    channels.forEach((channel, index) => {
      const decibels = levels[index] > 0 ? 20 * Math.log10(levels[index]) : -60;
      const level = Math.max(0, Math.min(1, (decibels + 60) / 60));
      if (!hold || level >= channel.peak || now >= channel.holdUntil) {
        channel.peak = level;
        channel.holdUntil = now + 750;
      }
      channel.meter.style.setProperty('--meter-empty', (1 - level) * 100 + '%');
      channel.meter.style.setProperty('--meter-peak', channel.peak * 100 + '%');
      channel.meter.classList.toggle('has-peak', channel.peak > 0);
    });
  }
  setChannels(Math.min(channelCount, 8));
  return {element, show, reset};
}

function thumbnailAudioMeter(poster, asset) {
  if (!(asset.audioChannels > 0)) return;
  let meter, timer;
  function reset() {
    clearTimeout(timer);
    meter?.reset();
  }
  function remove() {
    reset();
    meter?.element.remove();
    meter = undefined;
  }
  function seek(seconds) {
    clearTimeout(timer);
    if (!meter) {
      meter = makeAudioMeter(asset.audioChannels);
      poster.append(meter.element);
    }
    const cached = audioPeaksAt(asset, 'proxy', seconds, false);
    if (cached?.levels) {
      meter.show(cached.levels, false);
      return;
    }
    meter.reset();
    const deadline = Date.now() + 8000;
    function update() {
      if (!poster.isConnected) return;
      const peaks = audioPeaksAt(asset, 'proxy', seconds);
      if (peaks?.levels) {
        meter.show(peaks.levels, false);
      } else if (!peaks?.unavailable && Date.now() < deadline) {
        const wait = peaks?.retryAt ? Math.max(100, peaks.retryAt - Date.now()) : 150;
        timer = setTimeout(update, wait);
      }
    }
    timer = setTimeout(update, 65);
  }
  return {seek, reset, remove};
}

function videoAudioMeter(video, meter, asset, initialInput, current) {
  let input = initialInput, loop, next = 0;
  function stop() {
    cancelAnimationFrame(loop);
    loop = undefined;
    meter.reset();
  }
  function draw(timestamp) {
    if (loop == null || !current() || video.paused || video.ended || video.seeking || video.readyState < 2 || timestamp < next) return;
    next = timestamp + 45;
    const time = video.currentTime;
    const peaks = audioPeaksAt(asset, input, time);
    if (peaks?.levels) meter.show(peaks.levels, true);
    else meter.reset();
    const upcoming = time + 0.65;
    if (upcoming < video.duration && Math.floor(upcoming / audioPeakSegmentSeconds) > Math.floor(time / audioPeakSegmentSeconds)) {
      audioPeaksAt(asset, input, upcoming);
    }
  }
  function update(timestamp) {
    if (!current() || video.paused || video.ended || video.seeking || video.readyState < 2) return stop();
    draw(timestamp);
    loop = requestAnimationFrame(update);
  }
  function start() {
    if (loop != null || !current() || video.paused || video.seeking) return;
    next = 0;
    loop = requestAnimationFrame(update);
  }
  video.addEventListener('play', () => { if (current()) audioPeaksAt(asset, input, video.currentTime); });
  // WebKit can throttle animation frames while the window is inactive.
  video.addEventListener('timeupdate', () => draw(performance.now()));
  for (const event of ['playing','seeked']) video.addEventListener(event, start);
  for (const event of ['pause','ended','seeking','waiting','emptied','error']) video.addEventListener(event, stop);
  return value => { stop(); input = value; };
}
"""#

    static let audioMeterCSS = """
.viewer {position:relative;}
.audio-meter {
  position:absolute; z-index:1; left:12px; top:12px; display:flex; gap:3px;
  padding:5px 5px 14px; border:1px solid #ffffff30; border-radius:5px;
  background:#0b1016a6; pointer-events:none;
}
.audio-meter-channel {position:relative; display:block; width:6px; height:46px; background:#ffffff26;}
.audio-meter-fill {
  position:absolute; inset:0; clip-path:inset(var(--meter-empty,100%) 0 0);
  background:linear-gradient(to top,#52dc93 0% 70%,#f1cd62 70% 95%,#ff606b 95% 100%);
}
.audio-meter-peak {
  position:absolute; display:none; left:0; right:0; bottom:var(--meter-peak,0%); height:1px;
  transform:translateY(1px); background:#fff;
}
.has-peak .audio-meter-peak {display:block;}
.audio-meter-label {position:absolute; top:calc(100% + 2px); width:100%; text-align:center; color:#fff; font:8px/1 ui-monospace,monospace;}
.clip-poster .audio-meter {left:5px; top:auto; bottom:6px; gap:2px; padding:3px; border-radius:3px;}
.clip-poster .audio-meter-channel {width:4px; height:24px;}
.clip-poster .audio-meter-label {display:none;}
.clip-poster-compact .audio-meter {left:3px; bottom:3px;}
.clip-poster-compact .audio-meter-channel {width:3px; height:16px;}
"""
}
#endif
