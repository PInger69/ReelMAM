#if os(macOS) || os(iOS)
extension WebApp {
    static let css = #"""
/* Laid out like a Mac window: sidebar, toolbar, list, inspector. System type and colours, light and dark. */
:root {
  color-scheme: light;
  --window:#ffffff; --sidebar:#f1f0ef; --toolbar:#fbfbfb; --inspector:#f7f7f7; --stripe:#f5f5f5;
  --text:#1d1d1f; --secondary:#6e6e73; --tertiary:#a1a1a6; --separator:#dcdcdc;
  --accent:#007aff; --on-accent:#ffffff; --hover:rgba(0,0,0,.05); --sidebar-on:rgba(0,0,0,.09);
  --control:#ffffff; --control-edge:rgba(0,0,0,.16); --field:rgba(0,0,0,.06);
  --bad:#d70015; --ok:#248a3d; --mark:#ffe58a; --focus:rgba(0,122,255,.45);
  --sheet-shade:rgba(0,0,0,.25); --shadow:0 18px 50px rgba(0,0,0,.28);
}
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) {
  color-scheme: dark;
  --window:#1e1e1e; --sidebar:#2a2a2c; --toolbar:#262626; --inspector:#242424; --stripe:#242424;
  --text:#e8e8ea; --secondary:#98989d; --tertiary:#636366; --separator:#3a3a3c;
  --accent:#0a84ff; --on-accent:#ffffff; --hover:rgba(255,255,255,.06); --sidebar-on:rgba(255,255,255,.12);
  --control:#636366; --control-edge:rgba(255,255,255,.08); --field:rgba(255,255,255,.08);
  --bad:#ff6961; --ok:#30d158; --mark:#6b5a00; --focus:rgba(10,132,255,.55);
  --sheet-shade:rgba(0,0,0,.5); --shadow:0 18px 50px rgba(0,0,0,.6);
} }
:root[data-theme="dark"] {
  color-scheme: dark;
  --window:#1e1e1e; --sidebar:#2a2a2c; --toolbar:#262626; --inspector:#242424; --stripe:#242424;
  --text:#e8e8ea; --secondary:#98989d; --tertiary:#636366; --separator:#3a3a3c;
  --accent:#0a84ff; --on-accent:#ffffff; --hover:rgba(255,255,255,.06); --sidebar-on:rgba(255,255,255,.12);
  --control:#636366; --control-edge:rgba(255,255,255,.08); --field:rgba(255,255,255,.08);
  --bad:#ff6961; --ok:#30d158; --mark:#6b5a00; --focus:rgba(10,132,255,.55);
  --sheet-shade:rgba(0,0,0,.5); --shadow:0 18px 50px rgba(0,0,0,.6);
}
* { box-sizing:border-box; }
html, body { margin:0; height:100%; background:var(--window); color:var(--text);
  font:13px/1.35 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", Helvetica, Arial, sans-serif;
  -webkit-font-smoothing:antialiased; }
h1, h2, h3, p { margin:0; }
button, input { font:inherit; color:inherit; }
:focus-visible { outline:3px solid var(--focus); outline-offset:1px; }

/* Push buttons and fields */
button { height:24px; padding:0 11px; border-radius:6px; border:0; background:var(--control); cursor:default;
  box-shadow:0 0 0 .5px var(--control-edge), 0 1px 1.5px rgba(0,0,0,.14); white-space:nowrap; }
button:active { filter:brightness(.93); }
button.primary { background:var(--accent); color:var(--on-accent); font-weight:500; }
button:disabled { opacity:.45; }
button.large { height:30px; padding:0 14px; }
input { height:28px; border:0; border-radius:7px; background:var(--field); padding:0 8px; min-width:0; }
input::placeholder { color:var(--secondary); }
input.initials { width:120px; text-transform:uppercase; }
.search { position:relative; flex:0 1 260px; min-width:120px; }
#visual:not(:empty) { padding:14px; border-top:1px solid var(--separator); }
#visual:focus { outline:none; }
#visual h3 { margin:0 0 8px; }
.catalog-note { padding:8px 14px; color:var(--secondary); }
/* One line of fixed height: the visual search reports here without moving the clips below. */
.catalog-heading { display:flex; align-items:center; justify-content:space-between; gap:12px; height:44px; padding:0 14px; white-space:nowrap; }
#visual-jump button { color:var(--text); }
#visual-jump:not(:has(button)) { min-width:0; overflow:hidden; text-overflow:ellipsis; }
.moments { display:grid; grid-template-columns:repeat(auto-fill,minmax(190px,1fr)); gap:10px; }
.moment { text-align:left; padding:0; overflow:hidden; width:100%; height:auto; white-space:normal; }
.moment img { display:block; width:100%; aspect-ratio:16/9; object-fit:contain; background:#111; }
.moment span,.moment small { display:block; padding:4px; overflow-wrap:anywhere; }
.moment small { color:var(--secondary); padding-left:0; }
#similar-shots .similar-reference { margin-bottom:8px; overflow-wrap:anywhere; }
.search input { width:100%; padding-left:27px; }
.search::before { content:""; position:absolute; left:8px; top:7px; width:14px; height:14px; background:var(--secondary);
  -webkit-mask:var(--i-search) center/contain no-repeat; mask:var(--i-search) center/contain no-repeat; }

/* Icons: drawn as masks so they take the text colour */
:root {
  --i-search:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='black' stroke-width='1.6' stroke-linecap='round'%3E%3Ccircle cx='7' cy='7' r='4.5'/%3E%3Cpath d='M10.5 10.5 14 14'/%3E%3C/svg%3E");
  --i-film:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='black' stroke-width='1.3'%3E%3Crect x='1.5' y='2.5' width='13' height='11' rx='2'/%3E%3Cpath d='M4.5 2.5v11M11.5 2.5v11M1.5 6h3M1.5 10h3M11.5 6h3M11.5 10h3'/%3E%3C/svg%3E");
  --i-folder:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='black' stroke-width='1.3' stroke-linejoin='round'%3E%3Cpath d='M1.5 4.5a1.5 1.5 0 0 1 1.5-1.5h3l1.5 1.5H13a1.5 1.5 0 0 1 1.5 1.5v5.5A1.5 1.5 0 0 1 13 13H3a1.5 1.5 0 0 1-1.5-1.5z'/%3E%3C/svg%3E");
  --i-smart:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 16 16' fill='none' stroke='black' stroke-width='1.3' stroke-linecap='round'%3E%3Ccircle cx='8' cy='8' r='2.2'/%3E%3Cpath d='M8 1.8v2M8 12.2v2M1.8 8h2M12.2 8h2M3.6 3.6l1.4 1.4M11 11l1.4 1.4M3.6 12.4 5 11M11 5l1.4-1.4'/%3E%3C/svg%3E");
}
.icon { flex:none; width:16px; height:16px; background:currentColor; }
.icon.film { -webkit-mask:var(--i-film) center/contain no-repeat; mask:var(--i-film) center/contain no-repeat; }
.icon.folder { -webkit-mask:var(--i-folder) center/contain no-repeat; mask:var(--i-folder) center/contain no-repeat; }
.icon.smart { -webkit-mask:var(--i-smart) center/contain no-repeat; mask:var(--i-smart) center/contain no-repeat; }

/* Window */
.window { display:grid; grid-template-columns:clamp(156px,11vw,210px) minmax(0,1fr) clamp(420px,42vw,1080px); height:100vh; }

/* Sidebar */
.sidebar { display:flex; flex-direction:column; min-height:0; background:var(--sidebar); border-right:1px solid var(--separator); }
.brand { padding:16px 16px 6px; font-size:13px; font-weight:700; letter-spacing:-.01em; }
.sidebar nav { flex:1; overflow:auto; padding:4px 10px 10px; }
.sidebar h3 { margin:12px 8px 4px; font-size:11px; font-weight:600; color:var(--secondary); }
.item { display:flex; align-items:center; gap:7px; height:28px; padding:0 8px; border-radius:6px; cursor:default; }
.item .icon { color:var(--accent); }
.item .name { flex:1; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
.item .count { color:var(--secondary); font-variant-numeric:tabular-nums; font-size:12px; }
.item.on { background:var(--sidebar-on); }
.item { user-select:none; -webkit-user-select:none; }
.item.d0 { padding-left:4px; } .item.d1 { padding-left:8px; } .item.d2 { padding-left:22px; } .item.d3 { padding-left:36px; } .item.d4 { padding-left:50px; }
.account { display:flex; align-items:center; gap:8px; padding:10px 12px; border-top:1px solid var(--separator); }
.avatar { flex:none; width:26px; height:26px; border-radius:50%; background:var(--tertiary); color:#fff;
  display:flex; align-items:center; justify-content:center; font-size:10.5px; font-weight:600; }
.account .who { flex:1; min-width:0; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }

/* Content: toolbar over the clip list */
/* Each pane lays itself out for its own width, not the window's. Above the inspector so the divider on its edge stays reachable. */
.content { position:relative; z-index:1; container:content / inline-size; display:flex; flex-direction:column; min-width:0; min-height:0; }
.toolbar { display:flex; align-items:center; gap:10px; height:52px; padding:0 14px 0 18px; background:var(--toolbar); border-bottom:1px solid var(--separator); }
.toolbar .titles { flex:1; min-width:0; }
.toolbar h1 { font-size:15px; font-weight:700; letter-spacing:-.01em; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; }
.toolbar .sub { font-size:11px; color:var(--secondary); }
.toolbar input[type=date] { flex:none; }
.list { flex:1; overflow:auto; }
table { width:100%; border-collapse:separate; border-spacing:0; font-variant-numeric:tabular-nums; }
th, td { text-align:left; padding:0 10px; height:26px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; max-width:320px; }
th { position:sticky; top:0; z-index:1; height:27px; background:var(--window); color:var(--secondary); font-size:11px; font-weight:500;
  border-bottom:1px solid var(--separator); }
th + th { box-shadow:inset 1px 0 0 var(--separator); }
td:first-child, th:first-child { padding-left:18px; }
td.name { display:flex; align-items:center; gap:7px; max-width:none; }
td.name .icon { color:var(--secondary); width:14px; height:14px; }
td.name { min-height:56px;height:auto;padding-top:4px;padding-bottom:4px; }
.clip-name-info {display:grid;gap:3px;min-width:0;}
.clip-filename {overflow:hidden;text-overflow:ellipsis;}
.clip-poster {position:relative;display:block;aspect-ratio:16/9;width:100%;overflow:hidden;background:#202224;}
.clip-poster-compact {width:84px;height:48px;border-radius:3px;flex:none;}
.clip-poster img,.clip-poster>.poster-missing {position:absolute;inset:0;width:100%;height:100%;}
.clip-poster img {display:block;object-fit:contain;}
.clip-poster .clip-scrub-preview {background:#111;pointer-events:none;}
.clip-scrub-label,.clip-scrub-cursor {position:absolute;pointer-events:none;}
.clip-scrub-label {right:4px;bottom:5px;padding:1px 4px;border-radius:3px;background:#111;color:white;font:600 11px/1.3 ui-monospace,monospace;}
.clip-poster-compact .clip-scrub-label {bottom:3px;font-size:9px;}
.clip-scrub-cursor {bottom:0;width:2px;height:4px;background:white;}
.clip-poster.source-offline::after {content:'';position:absolute;inset:0;pointer-events:none;border:2px solid #ff4e4e;border-radius:inherit;}
.clip-availability {display:flex;min-width:0;flex-wrap:wrap;align-items:center;gap:4px;}
.clip-availability:empty {display:none;}
.clip-status-badge {display:inline-block;padding:1px 5px;font-size:11px;font-weight:600;border:1px solid var(--separator);border-radius:4px;line-height:1.35;white-space:nowrap;}
.source-offline-badge,.proxy-unavailable-badge {color:var(--bad);border-color:currentColor;}
.proxy-ready-badge {color:var(--ok);}
.proxy-missing-badge {color:var(--secondary);background:var(--field);}
tbody tr.on .clip-status-badge {background:var(--window);}
.bin-pages { display:flex; align-items:center; justify-content:center; gap:12px; }
.player-back { display:none; }
.window .inspector.full-player { position:fixed; inset:0; z-index:4; display:flex; flex-direction:column; background:var(--window); overflow:auto; }
.full-player .player-back { display:block; align-self:flex-start; margin:8px 16px; }
.full-player .expand-player { display:none; }
.full-player .viewer { flex:0 0 auto; display:grid; place-items:center; background:#111; height:clamp(180px,77vh,90vh); }
.window .full-player .viewer video,.window .full-player .viewer img { width:100%; height:100%; max-height:77vh; object-fit:contain; }
.viewer .still-preview { width:100%; display:block; object-fit:contain; }
.viewer .unavailable { color:#eee; padding:26px 12px; text-align:center; }
tbody tr { cursor:default; }
tbody tr:nth-child(even) { background:var(--stripe); }
tbody tr.on { background:var(--accent); color:var(--on-accent); }
tbody tr.on td, tbody tr.on .icon { color:var(--on-accent); }
td.num { color:var(--secondary); }
.dim { color:var(--secondary); } .bad { color:var(--bad); } .ok { color:var(--ok); }
.empty { display:flex; flex-direction:column; align-items:center; justify-content:center; gap:8px; min-height:220px; height:100%;
  padding:32px; text-align:center; color:var(--secondary); }
.empty .icon { width:40px; height:40px; color:var(--tertiary); }
.empty strong { font-size:15px; color:var(--text); }
.more { padding:10px 18px; color:var(--secondary); font-size:12px; }

#cast-bin {display:none;}
.cast-bin-open #cast-bin {display:block;}
.cast-bin-open #faces,.cast-bin-open #main,.cast-bin-open #visual,.cast-bin-open .toolbar .search,.cast-bin-open .toolbar input[type=date] {display:none;}
.cast-tools {padding:12px 16px;display:grid;gap:9px;border-bottom:1px solid var(--separator);}
.cast-filters,.dialogue-line {display:flex;align-items:center;gap:7px;flex-wrap:wrap;}
.cast-filters select,.dialogue-line select {max-width:100%;}
.cast-filters button[aria-pressed=true] {background:var(--accent);color:white;}
.cast-grid {display:grid;grid-template-columns:repeat(auto-fill,minmax(164px,1fr));gap:12px;padding:14px;}
.cast-tile {padding:0 0 8px;display:flex;align-items:stretch;flex-direction:column;gap:5px;white-space:normal;height:auto;text-align:left;overflow:hidden;}
.cast-tile strong,.cast-tile small,.cast-tile>span {padding:0 8px;overflow-wrap:anywhere;}
.cast-tile img,.poster-missing {aspect-ratio:16/9;width:100%;object-fit:contain;background:#202426;color:white;}
.poster-missing {display:grid;place-items:center;}
.cast-table {overflow:auto;}
.pages {padding:10px 16px;}
.dialogue-line {padding:4px 0;}
.dialogue-line .line-text {text-align:left;white-space:normal;height:auto;}
/* Inspector */
.inspector { min-height:0; overflow:auto; background:var(--inspector); border-left:1px solid var(--separator); }
.viewer { background:#101112; display:grid; place-items:center; }
.inspector:not(.full-player) .viewer :is(video,img) { width:100%; height:auto; aspect-ratio:16/9; max-height:53vh; object-fit:contain; }
.review-toolbar {display:flex; gap:6px; flex-wrap:wrap; align-items:center; padding:7px 12px; border-bottom:1px solid var(--separator);}
.review-toolbar select,.review-choice select {font:inherit; color:inherit; background:var(--field); border:1px solid var(--separator); border-radius:6px; min-height:27px; max-width:100%;}
.review-toolbar button {height:27px;}
.review-toolbar .layout-switch {margin-left:auto;}
.clip-batch {display:flex;align-items:center;gap:6px;flex-wrap:wrap;padding:7px 12px;border-bottom:1px solid var(--separator);}
.clip-batch button {height:27px;}
.clip-batch .batch-count {color:var(--secondary);font-variant-numeric:tabular-nums;}
.clip-batch .batch-message:empty {display:none;}
/* Show in Finder: a button that opens its two choices beneath it. */
.batch-finder {position:relative;}
.batch-finder summary {display:flex;align-items:center;gap:6px;height:27px;padding:0 11px;border-radius:6px;background:var(--control);
  box-shadow:0 0 0 .5px var(--control-edge), 0 1px 1.5px rgba(0,0,0,.14);white-space:nowrap;list-style:none;cursor:default;}
.batch-finder summary::-webkit-details-marker {display:none;}
.batch-finder summary::after {content:'';width:5px;height:5px;border-right:1px solid currentColor;border-bottom:1px solid currentColor;transform:translateY(-2px) rotate(45deg);}
.batch-finder.is-disabled summary {opacity:.45;}
.batch-menu {position:absolute;z-index:5;top:calc(100% + 4px);left:0;display:grid;gap:4px;padding:5px;border-radius:8px;
  background:var(--window);box-shadow:0 0 0 .5px var(--control-edge), var(--shadow);}
.batch-menu button {width:100%;text-align:left;}
.side-menu {position:fixed;top:auto;z-index:50;min-width:180px;}
.clip-marquee {position:fixed;z-index:40;pointer-events:none;border:1px solid var(--accent);background:color-mix(in srgb,var(--accent) 15%,transparent);border-radius:2px;}
.locked-badge {color:var(--secondary);border-color:currentColor;}
/* The arrow opens and closes a folder in the tree without changing what the clip area shows. */
.twirl {flex:none;display:grid;place-items:center;align-self:stretch;width:18px;margin-right:-5px;}
.twirl::before {content:'';width:5px;height:5px;border-right:1.5px solid currentColor;border-bottom:1.5px solid currentColor;transform:rotate(-45deg);opacity:.7;}
.twirl:hover::before {opacity:1;}
.twirl.leaf::before {display:none;}
.item[aria-expanded="true"]>.twirl::before {transform:rotate(45deg);}
.item.picked,.bin-tile.picked {box-shadow:inset 0 0 0 1.5px var(--accent);}
/* Bins inside the open bin, and the way back up. */
.bin-trail {display:flex;flex-wrap:wrap;align-items:center;gap:4px;padding:8px 12px 0;color:var(--secondary);}
.bin-trail button {max-width:100%;overflow:hidden;text-overflow:ellipsis;padding:0 6px;background:transparent;box-shadow:none;}
.bin-trail button:hover {background:var(--hover);}
.bin-trail strong {padding:0 6px;color:var(--text);overflow-wrap:anywhere;}
.bin-tile {display:flex;flex-direction:column;align-items:stretch;justify-content:flex-start;user-select:none;-webkit-user-select:none;}
.bin-tile .clip-poster {display:grid;place-items:center;background:var(--field);}
.bin-tile .icon {width:44px;height:44px;color:var(--accent);}
#main tr.bin-row td {user-select:none;-webkit-user-select:none;}
#main tr.bin-row .icon {width:18px;height:18px;color:var(--accent);}
#main tr.bin-row.picked td {background:color-mix(in srgb,var(--accent) 15%,var(--window));}
#main :is(th,td):first-child {min-width:250px;}
@container content (max-width:760px) { #main .minor {display:none;} }
/* Phones have their own toolbar layout. */
@media (min-width:641px) {
@container content (max-width:480px) {
  .toolbar {height:auto;flex-wrap:wrap;padding:8px 12px;}
  .toolbar .titles {flex:1 0 100%;}
  .toolbar .search {flex:1 1 140px;}
  .review-toolbar .layout-switch {margin-left:0;}
}
}
.cast-bin-open .clip-batch,.people-open .clip-batch {display:none;}
#main tr.on.clip-batch-selected td {color:var(--text);}
#main tr.clip-batch-selected td,#main .clip-tile.clip-batch-selected {background:color-mix(in srgb,var(--accent) 15%,var(--window));}
.cast-bin-open .layout-switch,.people-open .review-toolbar {display:none;}
.review-choice,.review-read {display:flex; align-items:center; gap:6px; flex-wrap:wrap; margin:7px 0;}
.review-choice > span,.review-read > span {min-width:76px;color:var(--secondary);}
.review-choice button[aria-pressed=true] {background:var(--accent);color:var(--on-accent);}
.clip-tiles {display:grid; grid-template-columns:repeat(auto-fill,minmax(min(185px,100%),1fr)); padding:12px; gap:12px;}
.clip-tile {display:block; width:100%; height:auto; padding:0 0 8px; overflow:hidden; text-align:left; background:var(--window);}
.clip-tile.on {outline:2px solid var(--accent);}
.clip-tile :is(strong,small) {display:block;overflow:hidden;text-overflow:ellipsis;margin:4px 8px 0;}
.clip-tile small {color:var(--secondary);}
.clip-tile .clip-availability {margin:5px 8px 0;}
.tile-mark {display:inline-block; margin:4px 0 0 8px; font-size:11px;}

.faces { padding:14px 18px; border-bottom:1px solid var(--separator); }
.faces[hidden], .people-open #visual, .people-open #main, .people-open .inspector, .people-open input[type=date] { display:none; }
.people-open .content { grid-column:2/-1; }
.faces header { display:flex; gap:10px; align-items:center; flex-wrap:wrap; margin-bottom:10px; }
.face-guide, .face-feedback { margin:0 0 10px; }
.face-feedback:empty { display:none; }
#face-matches { padding:12px; margin-bottom:14px; border:1px solid var(--accent); border-radius:8px; }
.appearance-action form { flex-wrap:wrap; }
#face-matches .row { flex-wrap:wrap; }
#face-matches form input[hidden] { display:none; }
#face-matches p { margin:0 0 8px; }
.faces h2 { font-size:16px; margin:0; }
.face-grid { display:grid; grid-template-columns:repeat(auto-fill,minmax(min(270px,100%),1fr)); gap:12px; }
.face-card { display:flex; flex-direction:column; gap:6px; min-width:0; padding:8px; border:1px solid var(--separator); border-radius:8px; background:var(--window); }
.face-card img { display:block; width:100%; height:auto; aspect-ratio:1; max-height:360px; object-fit:contain; background:var(--field); border-radius:4px; }
.face-card form { display:flex; gap:4px; align-items:center; }
.face-card input { min-width:0; width:100%; }
.face-card button { flex:none; }
.faces footer { display:flex; gap:8px; align-items:center; margin-top:10px; }
@media(max-width:640px) { .people-open .content { grid-column:1; } }
.found-tags h4 { margin:10px 0 5px; font-size:12px; font-weight:500; color:var(--secondary); }
.found-tags ul { display:flex; flex-wrap:wrap; gap:6px; margin:0; padding:0; list-style:none; }
.found-tags li { display:inline-flex; max-width:100%; border:1px solid var(--separator); border-radius:6px; }
.found-tags li > * { height:auto; min-width:0; border:0; background:none; box-shadow:none; padding:4px 8px; overflow-wrap:anywhere; text-align:left; white-space:normal; }
.found-tags li > .found-remove { flex:none; padding:4px 8px 4px 2px; color:var(--secondary); }
.tag-ranges summary { cursor:pointer; margin:6px 0; }
.cast-entry, .tag-entry { display:flex; align-items:baseline; gap:8px; margin:5px 0; }
.face-card .row:empty, .face-card [role=status]:empty { display:none; }
.face-card .row { flex-wrap:wrap; }
video { display:block; width:100%; max-height:46vh; background:#000; }
.transport { display:flex; flex-wrap:wrap; align-items:baseline; gap:10px; padding:10px 16px 0; }
.tc { font:600 19px ui-monospace, "SF Mono", Menlo, monospace; letter-spacing:.02em; }
.hint { color:var(--secondary); font-size:11px; }
.head { padding:10px 16px 12px; border-bottom:1px solid var(--separator); }
.head h2 { font-size:13px; font-weight:600; overflow-wrap:anywhere; }
.head .dim { font-size:12px; margin-top:1px; }
.status { color:var(--secondary); font-size:12px; margin-top:6px; }
.status:empty { display:none; }
.row { display:flex; gap:8px; align-items:center; flex-wrap:wrap; margin-top:10px; }
.group { padding:12px 16px; border-bottom:1px solid var(--separator); }
.group:last-child { border-bottom:0; }
.group h3 { font-size:12px; font-weight:600; margin-bottom:7px; }
dl { display:grid; grid-template-columns:104px minmax(0,1fr); gap:4px 10px; margin:0; font-size:12px; }
dt { color:var(--secondary); text-align:right; } dd { margin:0; overflow-wrap:anywhere; }
.seg { display:flex; gap:10px; padding:4px 6px; margin:0 -6px; border-radius:5px; cursor:default; font-size:12.5px; }
.seg:hover { background:var(--hover); }
.seg .t { flex:none; color:var(--accent); font:12px ui-monospace, "SF Mono", Menlo, monospace; padding-top:1px; }
.seg mark { background:var(--mark); color:inherit; border-radius:2px; }
.chip { display:inline-block; background:var(--field); border-radius:5px; padding:2px 7px; margin:0 4px 4px 0; font-size:12px; }

/* Email-code accounts share the same sign-in flow on desktop and browser. */
.account-form {display:grid;gap:14px;width:100%;text-align:left;margin:18px 0}
.account-form label {display:grid;gap:6px;font-size:13px}
.account-form [hidden] {display:none!important}
.account-form input {padding:10px;border:1px solid var(--separator);border-radius:7px;background:var(--control);color:var(--text)}
.account-form button {min-height:36px}
.account-signin {padding-top:12vh!important}
/* Sheet and sign-in */
.modal { position:fixed; inset:0; z-index:10; background:var(--sheet-shade); display:flex; align-items:flex-start; justify-content:center; padding-top:14vh; }
.card { background:var(--window); border-radius:12px; padding:20px; width:min(420px,92vw); box-shadow:var(--shadow), 0 0 0 .5px var(--control-edge); }
.card h2 { font-size:13px; font-weight:700; margin-bottom:6px; }
.card p { font-size:12px; }
.card .row { justify-content:flex-end; margin-top:14px; }
.card .row input { margin-right:auto; }
.signin { display:flex; flex-direction:column; align-items:center; gap:8px; max-width:420px; margin:0 auto; padding:22vh 20px 0; text-align:center; }
.signin .icon { width:56px; height:56px; color:var(--accent); }
.signin h2 { font-size:20px; font-weight:700; letter-spacing:-.01em; }

@media (max-width:1100px) {
  html, body { height:auto; }
  .window { grid-template-columns:200px minmax(0,1fr); grid-template-rows:minmax(260px,46vh) auto; height:auto; min-height:100vh; }
  .inspector { grid-column:1/-1; border-left:0; border-top:1px solid var(--separator); }
  .inspector:not(.full-player) .viewer :is(video,img) { max-height:60vh; }
}
@media (max-width:640px) {
  .window { grid-template-columns:minmax(0,1fr); grid-template-rows:auto minmax(240px,44vh) auto; }
  .sidebar { border-right:0; border-bottom:1px solid var(--separator); }
  .sidebar nav { max-height:150px; }
  .toolbar { height:auto; flex-wrap:wrap; padding:8px 12px; }
  .search { flex-basis:100%; }
}
"""#
}
#endif
