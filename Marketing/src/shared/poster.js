/* GitOK 界面模拟器 — renderGitOK({ lang, view })，view ∈ projects|commit|diff|toolkit */
(() => {
  const PACKS = {
    hans: {
      badge: "macOS Git 工作台",
      tabs: ["Git", "横幅", "图标"],
      statusT: "当前状态", statusN: "0 未提交",
      repoH: "仓库信息", repoL: "本地仓库", repoR: "远程仓库", repoB: "当前分支",
      okT: "没有本地更改", okS: "全部更改已提交到本地仓库",
      times: ["3 小时前", "5 小时前", "昨天", "昨天", "2 天前", "3 天前"],
      stagedT: "已暂存改动", styleP: "Emoji 规范", coP: "共同作者",
      commitB: "提交", pushB: "提交并推送", coT: "共同作者",
      filesT: "更改的文件",
      bannerT: "横幅生成", bannerSubT: "精美横幅，一步生成并导出",
      titleK: "标题", subK: "副标题", tplP: "经典模板", devP: "iMac", genB: "生成横幅",
      iconT: "图标生成", iconSubT: "自动适配各平台尺寸", exportB: "导出全部",
      bannerSub: "macOS Git 工作台", bannerF: ["多项目管理", "规范提交信息"],
      desc: ["深色表面下新增/删除行需要更高对比度，", "按主题分别取值，并同步更新 glow 透明度。"],
    },
    hant: {
      badge: "macOS Git 工作區",
      tabs: ["Git", "橫幅", "圖示"],
      statusT: "目前狀態", statusN: "0 未提交",
      repoH: "儲存庫資訊", repoL: "本機儲存庫", repoR: "遠端儲存庫", repoB: "目前分支",
      okT: "沒有本地更改", okS: "全部更改已提交到本地儲存庫",
      times: ["3 小時前", "5 小時前", "昨天", "昨天", "2 天前", "3 天前"],
      stagedT: "已暫存改動", styleP: "Emoji 規範", coP: "共同作者",
      commitB: "提交", pushB: "提交並推送", coT: "共同作者",
      filesT: "更改的檔案",
      bannerT: "橫幅生成", bannerSubT: "精美橫幅，一步生成並導出",
      titleK: "標題", subK: "副標題", tplP: "經典模板", devP: "iMac", genB: "生成橫幅",
      iconT: "圖標生成", iconSubT: "自動適配各平臺尺寸", exportB: "導出全部",
      bannerSub: "macOS Git 工作區", bannerF: ["多專案管理", "規範提交訊息"],
      desc: ["深色表面下新增/刪除行需要更高對比度，", "按主題分別取值，並同步更新 glow 透明度。"],
    },
    en: {
      badge: "Git Workbench for macOS",
      tabs: ["Git", "Banner", "Icon"],
      statusT: "Current Status", statusN: "0 uncommitted",
      repoH: "Repository Info", repoL: "Local Repository", repoR: "Remote Repository", repoB: "Current Branch",
      okT: "No Local Changes", okS: "All changes are committed locally",
      times: ["3 hours ago", "5 hours ago", "Yesterday", "Yesterday", "2 days ago", "3 days ago"],
      stagedT: "Staged Changes", styleP: "Emoji style", coP: "Co-authors",
      commitB: "Commit", pushB: "Commit & Push", coT: "Co-authors",
      filesT: "Changed Files",
      bannerT: "Banner Generation", bannerSubT: "Generate and export in one step",
      titleK: "Title", subK: "Subtitle", tplP: "Classic", devP: "iMac", genB: "Generate",
      iconT: "Icon Generation", iconSubT: "Sized for every platform", exportB: "Export All",
      bannerSub: "Git workbench for macOS", bannerF: ["Multi-project management", "Well-formed commits"],
      desc: ["Added/removed lines need higher contrast on", "dark surfaces; pick per-theme glow values."],
    },
  };

  const SVG = {
    sidebar: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="3"/><path d="M9.5 4v16"/></svg>',
    plus: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 5v14M5 12h14"/></svg>',
    branch: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="6" cy="6" r="2.4"/><circle cx="6" cy="18" r="2.4"/><circle cx="17" cy="9" r="2.4"/><path d="M6 8.4v7.2M17 11.4c0 3-2.5 4-5.5 4"/></svg>',
    refresh: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 11a8 8 0 0 0-14.9-3M4 13a8 8 0 0 0 14.9 3"/><path d="M20 4v4h-4M4 20v-4h4"/></svg>',
    pull: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M12 7v9M8 13l4 4 4-4"/></svg>',
    caret: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M6 9l6 6 6-6"/></svg>',
    folder: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round"><path d="M3 6a2 2 0 0 1 2-2h4l2 2.5h8a2 2 0 0 1 2 2V18a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V6z"/></svg>',
    cloud: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M7 18a4.5 4.5 0 0 1-.4-9A5.5 5.5 0 0 1 17.3 8.6 4 4 0 0 1 17 18H7z"/></svg>',
    ok: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 12.5l5 5 10-11"/></svg>',
    history: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3.5 2"/></svg>',
    person: '<svg viewBox="0 0 24 24" fill="currentColor"><circle cx="12" cy="8" r="4"/><path d="M4 20c0-3.3 3.6-5.5 8-5.5s8 2.2 8 5.5v1H4v-1z"/></svg>',
    globe: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c2.7 2.6 4 5.7 4 9s-1.3 6.4-4 9c-2.7-2.6-4-5.7-4-9s1.3-6.4 4-9z"/></svg>',
    book: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"><path d="M4 19.5A2.5 2.5 0 0 1 6.5 17H20V4a2 2 0 0 0-2-2H6.5A2.5 2.5 0 0 0 4 4.5v15z"/><path d="M4 19.5A2.5 2.5 0 0 0 6.5 22H20v-5"/></svg>',
    doc: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round"><path d="M6 2.5h8L19 8v13a1.5 1.5 0 0 1-1.5 1.5h-11A1.5 1.5 0 0 1 5 21V4a1.5 1.5 0 0 1 1-1.5z"/><path d="M13.5 3v5H19"/></svg>',
    arrowR: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12h13M13 6l6 6-6 6"/></svg>',
    check: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 12.5l5 5 10-11"/></svg>',
    up: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M12 19V5M6 11l6-6 6 6"/></svg>',
  };

  const PROJECTS = ["GitOK", "Cisum", "Netto", "Wakey", "Kuzee", "Lumi", "TablePro"];

  const COMMITS = [
    { t: "fix: isolate toolbar from theme background", a: "An", d: "2026-11-29 16:59" },
    { t: "feat: springy page-turn animation", a: "An", d: "2026-11-29 14:50" },
    { t: "improve: smoother reader scrolling", a: "Nookery", d: "2026-11-28 22:30" },
    { t: "refactor: extract DiffLineView", a: "Nookery", d: "2026-11-28 22:28" },
    { t: "docs: plugin authoring guide", a: "An", d: "2026-11-27 18:12" },
    { t: "chore: bump dependencies", a: "Nookery", d: "2026-11-26 11:40" },
  ];

  const STAGED = [
    { b: "M", p: "PluginGitDiff/Views", f: "GitDiffPaneView.swift", add: 18, del: 6 },
    { b: "A", p: "PluginGitDiff/Support", f: "DiffTheme.swift", add: 42, del: 0 },
    { b: "M", p: "PluginCommitList/Views", f: "CommitRailView.swift", add: 9, del: 3 },
    { b: "D", p: "PluginIcon", f: "IconExporter.swift", add: 0, del: 14 },
    { b: "M", p: "PluginBanner", f: "BannerRenderView.swift", add: 5, del: 2 },
  ];

  const DIFF_FILES = [
    { f: "GitDiffPaneView.swift", add: 18, del: 6 },
    { f: "DiffTheme.swift", add: 42, del: 0 },
    { f: "CommitRailView.swift", add: 9, del: 3 },
    { f: "ThemeAppearanceKind.swift", add: 2, del: 2 },
    { f: "GitDiffContent.swift", add: 7, del: 1 },
  ];

  const DIFF_LINES = [
    { c: "hunk", s: "@@ -120,7 +120,9 @@ updateContrast()" },
    { c: "ctx", s: "  let base = theme.palette.primary" },
    { c: "ctx", s: "  let surface = theme.atmosphere.medium" },
    { c: "del", s: "  let contrast = 0.42" },
    { c: "add", s: "  let contrast = isDark ? 0.55 : 0.46" },
    { c: "add", s: "  let glow = primary.opacity(0.10)" },
    { c: "ctx", s: "  view.layer.cornerRadius = 8" },
    { c: "hunk", s: "@@ -132,6 +134,8 @@ applyGlow()" },
    { c: "ctx", s: "  if isDark {" },
    { c: "add", s: "    glow += 0.04" },
    { c: "ctx", s: "  }" },
    { c: "ctx", s: "  view.layer.borderColor = base.cgColor" },
    { c: "ctx", s: "}" },
  ];

  const TOOL_ICONS = [
    { c: "ag", t: "▲", bg: "#111827" },
    { c: "kiro", t: "K", bg: "#4f46e5" },
    { c: "code", t: "&lt;&gt;", bg: "#22a6f2" },
    { c: "term", t: ">_", bg: "#0f172a" },
    { c: "xcode", t: "X", bg: "#1d6ff2" },
  ];

  const fmt = (n) => `<span class="add">+${n.add}</span> <span class="del">−${n.del}</span>`;

  const projectsView = (p) => `
    <div class="commits">
      <div class="status-chip">${SVG.history}<div><div class="sc-t">${p.statusT}</div><div class="sc-n">${p.statusN}</div></div></div>
      ${COMMITS.map((c, i) => `
        <div class="commit-item">
          <div class="cm-title">${c.t}</div>
          <div class="cm-meta">${c.a} · ${p.times[i]}</div>
          <div class="cm-date">${c.d}</div>
        </div>`).join("")}
    </div>
    <div class="info">
      <div class="ok-block">
        <div class="ok-ring">${SVG.ok}</div>
        <div class="ok-t">${p.okT}</div>
        <div class="ok-s">${p.okS}</div>
      </div>
      <div class="repo-card">
        <div class="repo-h">${p.repoH}</div>
        <div class="r-row">${SVG.folder}<span class="r-k">${p.repoL}</span><span class="r-v">/Users/colorfy/Code/Coffic/Kuzee</span></div>
        <div class="r-row">${SVG.cloud}<span class="r-k">${p.repoR}</span><span class="r-v">https://github.com/CofficLab/Kuzee.git</span></div>
        <div class="r-row">${SVG.branch}<span class="r-k">${p.repoB}</span><span class="r-v">main</span></div>
      </div>
    </div>`;

  const commitView = (p) => `
    <div class="staged">
      <div class="sec-t">${p.stagedT} <span class="sec-n">${STAGED.length}</span></div>
      ${STAGED.map((s) => `
        <div class="f-row">
          <div class="f-name"><span class="f-badge ${s.b.toLowerCase()}">${s.b}</span><span class="f-file">${s.f}</span></div>
          <div class="f-path">${s.p}</div>
          <div class="f-count">${fmt(s)}</div>
        </div>`).join("")}
    </div>
    <div class="form">
      <div class="form-row">
        <span class="fp">😀 ${p.styleP} ${SVG.caret}</span>
        <span class="fp type">fix ${SVG.caret}</span>
        <span class="fp user">An ${SVG.caret}</span>
      </div>
      <div class="form-row" style="margin-top:6px">
        <span class="fp">＋ ${p.coP}</span>
      </div>
      <div class="title-box">fix: improve diff contrast in dark mode</div>
      <div class="desc-box">${p.desc.map((l) => `<div>${l}</div>`).join("")}
        <div style="margin-top:6px;color:#9ca3af">Co-authored-by: Claude &lt;claude@coffic.cn&gt;</div>
      </div>
      <div class="form-foot">
        <span class="btn ghost">${SVG.check}${p.commitB}</span>
        <span class="btn primary">${SVG.up}${p.pushB}</span>
      </div>
    </div>`;

  const diffView = (p) => `
    <div class="files">
      <div class="sec-t">${p.filesT} <span class="sec-n">5</span></div>
      ${DIFF_FILES.map((f) => `
        <div class="f-row">
          <div class="f-name"><span class="f-badge m">M</span><span class="f-file">${f.f}</span></div>
          <div class="f-count">${fmt(f)}</div>
        </div>`).join("")}
    </div>
    <div class="diff">
      <div class="diff-head">GitDiffPaneView.swift <span class="dh-count">${fmt(DIFF_FILES[0])}</span></div>
      ${DIFF_LINES.map((l) => `<div class="dl ${l.c}">${l.s}</div>`).join("")}
    </div>`;

  const toolkitView = (p) => `
    <div class="tk">
      <div class="tk-card">
        <div class="tk-head"><div class="sec-t">${p.bannerT}</div><span class="tk-sub">${p.bannerSubT}</span></div>
        <div class="tk-row">
          <div class="tk-form">
            <div class="tk-field"><span class="tk-k">${p.titleK}</span><span class="tk-v">GitOK</span></div>
            <div class="tk-field"><span class="tk-k">${p.subK}</span><span class="tk-v">${p.bannerSub}</span></div>
            <div class="tk-feats">${p.bannerF.map((f) => `• ${f}`).join("<br>")}</div>
            <div class="form-row" style="margin-top:7px">
              <span class="fp">${p.tplP} ${SVG.caret}</span>
              <span class="fp">${p.devP} ${SVG.caret}</span>
            </div>
            <div class="btn primary small" style="margin-top:8px;width:max-content">${p.genB}</div>
          </div>
          <div class="banner">
            <div><div class="b-t">GitOK</div><div class="b-s">${p.bannerSub}</div>
            <div class="b-f">${p.bannerF.map((f) => `• ${f}`).join("<br>")}</div></div>
            <img src="../../assets/gitok-icon.png" alt="">
          </div>
        </div>
      </div>
      <div class="tk-card">
        <div class="tk-head"><div class="sec-t">${p.iconT}</div><span class="tk-sub">${p.iconSubT}</span><span class="btn ghost small">${p.exportB}</span></div>
        <div class="icon-flow">
          <img class="big" src="../../assets/gitok-icon.png" alt="">
          <span class="icon-arrow">${SVG.arrowR}</span>
          <div class="icon-sizes">
            <img src="../../assets/gitok-icon.png" width="36" height="36" alt="">
            <img src="../../assets/gitok-icon.png" width="26" height="26" alt="">
            <img src="../../assets/gitok-icon.png" width="18" height="18" alt="">
          </div>
          <div class="pt-chips">
            <span class="pt on">iPhone</span><span class="pt on">iPad</span><span class="pt on">Mac</span>
          </div>
        </div>
      </div>
    </div>`;

  const VIEWS = { projects: projectsView, commit: commitView, diff: diffView, toolkit: toolkitView };
  const ACTIVE_TAB = { projects: 0, commit: 0, diff: 0, toolkit: 1 };

  const shell = (view, p) => {
    const seg = p.tabs.map((t, i) => `<span class="${i === ACTIVE_TAB[view] ? "on" : ""}">${t}</span>`).join("");
    const tools = TOOL_ICONS.map((ic) => `<span class="ti" style="background:${ic.bg}">${ic.t}</span>`).join("");
    return `
      <div class="gk-titlebar"><div class="traffic"><i></i><i></i><i></i></div>${SVG.sidebar}${SVG.plus}</div>
      <div class="mac-body">
        <div class="gk-sidebar">
          ${PROJECTS.map((n, i) => `<div class="sb-row ${i === 0 ? "on" : ""}">${n}</div>`).join("")}
        </div>
        <div class="gk-content">
          <div class="gk-toolbar">
            <div class="seg">${seg}</div>
            <div class="tool-ico">${tools}</div>
            <div class="branch-pill">${SVG.branch}main ${SVG.caret}</div>
          </div>
          <div class="gk-view">${VIEWS[view](p)}</div>
        </div>
      </div>
      <div class="gk-statusbar">
        <span style="display:flex;align-items:center;gap:5px">${SVG.branch}main</span>
        <span class="st-icons">${SVG.person}${SVG.globe}${SVG.book}${SVG.doc}${SVG.doc}</span>
      </div>`;
  };

  window.renderGitOK = (cfg) => {
    const p = PACKS[cfg.lang];
    document.getElementById(cfg.target || "screen").innerHTML = shell(cfg.view, p);
  };
})();
