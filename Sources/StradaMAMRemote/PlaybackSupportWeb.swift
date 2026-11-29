#if os(macOS) || os(iOS)
extension WebApp {
    static let playbackSupportJS = #"""
// The studio checks the proxy before its first delivery.
async function ready(proxyId, status, active = () => status.isConnected) {
  for (let tries = 0; tries < 360 && active(); tries++) {
    let res;
    try { res = await api('/v1/proxies/' + proxyId, { method: 'HEAD' }); } catch (e) { status.textContent = 'Your session ended. Open your invite link again.'; return false; }
    if (!active()) return false;
    if (res.status === 200) return true;
    if (res.status === 202) { status.textContent = 'Preparing your copy… this takes a moment the first time.'; await sleep(5000); continue; }
    if (res.status === 428) { await askInitials(); continue; }
    status.textContent = res.status === 503 ? 'Could not prepare this copy. Try again in a minute.' : 'This proxy is not available (' + res.status + ').';
    return false;
  }
  status.textContent = 'Still preparing. Check back shortly.'; return false;
}

// ---- keys: space, J K L, frame step ----------------------------------------
const keys = { video: null, asset: null, rate: 1 };
document.addEventListener('keydown', e => {
  const v = keys.video, a = keys.asset;
  if (!v || !a || e.target.matches('input, textarea, select, button, summary') || e.metaKey || e.ctrlKey || e.altKey) return;
  const frame = a.frameRateDen / a.frameRateNum;
  if (e.key === ' ' || e.key === 'k') { e.preventDefault(); if (e.key === ' ') keys.toggle?.(); else v.pause(); keys.rate = 1; v.playbackRate = 1; }
  else if (e.key === 'l') { keys.rate = v.paused ? 1 : Math.min(keys.rate * 2, 8); v.playbackRate = keys.rate; if (v.paused) keys.toggle?.(); }
  else if (e.key === 'j') { keys.step?.(-10); }
  else if (e.key === 'ArrowRight') { e.preventDefault(); keys.step?.(e.shiftKey ? 10 : 1); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); keys.step?.(e.shiftKey ? -10 : -1); }
});
"""#
}
#endif
