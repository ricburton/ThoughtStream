(() => {
  const state = {
    data: null,
    activeTab: "overview",
    gitMode: "upstream",
    gitFilter: "",
    timerId: null,
    diffFile: null,
    diffBase: "upstream",
  };

  const el = (id) => document.getElementById(id);

  function esc(str) {
    if (str === null || str === undefined) return "";
    return String(str)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function fmtTime(iso) {
    if (!iso) return "—";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso;
    const now = new Date();
    const sameDay =
      d.getFullYear() === now.getFullYear() &&
      d.getMonth() === now.getMonth() &&
      d.getDate() === now.getDate();
    const timePart = d.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false });
    if (sameDay) return timePart;
    const datePart = d.toLocaleDateString([], { month: "short", day: "numeric" });
    return `${datePart} ${timePart}`;
  }

  function fmtDuration(sec) {
    if (sec === null || sec === undefined) return "—";
    const s = Math.max(0, Math.round(sec));
    if (s < 60) return `${s}s`;
    if (s < 3600) return `${Math.floor(s / 60)}m ${s % 60}s`;
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    if (h < 48) return `${h}h ${m}m`;
    return `${Math.floor(h / 24)}d ${h % 24}h`;
  }

  function fmtAgo(ts, nowTs) {
    if (!ts) return "—";
    const delta = Math.max(0, (nowTs || Date.now() / 1000) - ts);
    return `${fmtDuration(delta)} ago`;
  }

  function shortHome(p) {
    if (!p) return "";
    return p.replace(/^\/Users\/[^/]+/, "~");
  }

  function showToast(msg) {
    const t = el("toast");
    t.textContent = msg;
    t.classList.remove("hidden");
    clearTimeout(showToast._tid);
    showToast._tid = setTimeout(() => t.classList.add("hidden"), 2200);
  }

  async function copyText(text, label) {
    try {
      await navigator.clipboard.writeText(text);
      showToast(`Copied ${label || "command"}`);
    } catch {
      showToast("Copy failed — select manually");
    }
  }

  function channelPill(channel) {
    switch (channel) {
      case "working":
        return '<span class="pill pill-sky">WORKING</span>';
      case "beta":
        return '<span class="pill pill-violet">Beta</span>';
      case "backup":
        return '<span class="pill pill-rose">Old Backup</span>';
      case "build_cache":
        return '<span class="pill pill-muted">Build Cache</span>';
      default:
        return '<span class="pill pill-emerald">Standard</span>';
    }
  }

  function shaTint(sha) {
    if (!sha) return "";
    let hash = 0;
    for (let i = 0; i < sha.length; i++) {
      hash = (hash * 31 + sha.charCodeAt(i)) % 360;
    }
    return `border-color: hsla(${hash}, 70%, 60%, 0.55); color: hsl(${hash}, 78%, 72%);`;
  }

  function renderHeader(data) {
    el("repo-path").textContent = shortHome(data.repo_root);
    el("updated-at").textContent = `Updated ${fmtTime(data.generated_at_iso)}`;

    const rb = el("restarts-badge");
    if (data.artifacts.restarts_paused) {
      rb.className = "pill pill-amber";
      rb.textContent = "restarts-paused: ON";
    } else {
      rb.className = "pill pill-emerald";
      rb.textContent = "restarts-paused: OFF";
    }

    el("tab-count-live").textContent =
      data.summary.running_apps_count + (data.summary.orphan_processes_count ? `+${data.summary.orphan_processes_count}` : "");
    el("tab-count-built").textContent = data.summary.primary_bundles_count;
    el("tab-count-git").textContent =
      data.summary.real_uncommitted_new + data.summary.real_uncommitted_modified;
    el("tab-count-timeline").textContent = data.timeline.length;
  }

  function renderAlerts(data) {
    const strip = el("alerts-strip");
    if (!data.alerts.length) {
      strip.innerHTML = "";
      return;
    }
    strip.innerHTML = data.alerts
      .map(
        (a) => `
        <div class="alert-banner ${esc(a.level)}">
          <span class="alert-title">${esc(a.title)}</span>
          <span class="alert-detail mono">${esc(shortHome(a.detail))}</span>
        </div>`
      )
      .join("");
  }

  function renderPipeline(data) {
    const s = data.summary;
    const g = data.git;
    const nowTs = data.generated_at;
    const staleCnt = s.files_edited_since_latest_build || 0;
    const buildPill =
      staleCnt > 0
        ? `<span class="pill pill-amber">Stale (${staleCnt} edits)</span>`
        : '<span class="pill pill-emerald">Fresh</span>';

    const livePill =
      s.orphan_processes_count > 0
        ? `<span class="pill pill-rose">${s.orphan_processes_count} orphan${s.orphan_processes_count > 1 ? "s" : ""}</span>`
        : s.running_apps_count > 1
        ? `<span class="pill pill-amber">${s.running_apps_count} concurrent</span>`
        : s.running_apps_count === 1
        ? '<span class="pill pill-emerald">1 clean</span>'
        : '<span class="pill pill-muted">None</span>';

    const gitPill =
      g.behind_count > 0
        ? `<span class="pill pill-violet">${g.ahead_count}↑ ${g.behind_count}↓ ${esc(g.upstream || "")}</span>`
        : g.ahead_count > 0
        ? `<span class="pill pill-sky">${g.ahead_count} ahead</span>`
        : '<span class="pill pill-emerald">In sync</span>';

    const activeEdit =
      s.newest_source_ts && nowTs - s.newest_source_ts <= 180
        ? '<span class="pill pill-amber">Active edit</span>'
        : '<span class="pill pill-muted">Idle</span>';

    const realTotal = s.real_uncommitted_new + s.real_uncommitted_modified;

    el("pipeline-strip").innerHTML = `
      <div class="stage-card" data-jump="timeline">
        <div class="stage-top">
          <span class="stage-kicker">1. Working Tree</span>
          ${activeEdit}
        </div>
        <div class="stage-metric">
          <span>${esc(fmtAgo(s.newest_source_ts, nowTs))}</span>
        </div>
        <div class="stage-foot mono" title="${esc(s.newest_source_path || "")}">
          ${esc(s.newest_source_path || "No source files")}
        </div>
      </div>

      <div class="stage-card" data-jump="built">
        <div class="stage-top">
          <span class="stage-kicker">2. Built Bundles</span>
          ${buildPill}
        </div>
        <div class="stage-metric">
          <span>${s.primary_bundles_count}</span>
          <span class="stage-metric-unit">apps (+${s.backup_bundles_count} backups)</span>
        </div>
        <div class="stage-foot mono">
          Latest binary: ${esc(fmtTime(s.latest_build_iso))}
        </div>
      </div>

      <div class="stage-card" data-jump="live">
        <div class="stage-top">
          <span class="stage-kicker">3. Live Right Now</span>
          ${livePill}
        </div>
        <div class="stage-metric">
          <span>${s.running_apps_count}</span>
          <span class="stage-metric-unit">GUI app${s.running_apps_count === 1 ? "" : "s"} running</span>
        </div>
        <div class="stage-foot">
          ${data.live.total_processes} total ThoughtStream/Codex process${data.live.total_processes === 1 ? "" : "es"}
        </div>
      </div>

      <div class="stage-card" data-jump="git">
        <div class="stage-top">
          <span class="stage-kicker">4. Checked In (${esc(g.branch)})</span>
          ${gitPill}
        </div>
        <div class="stage-metric">
          <span>${realTotal}</span>
          <span class="stage-metric-unit">real uncommitted (${s.real_uncommitted_new} new, ${s.real_uncommitted_modified} mod)</span>
        </div>
        <div class="stage-foot">
          Raw git status shows ${s.raw_git_dirty_total} dirty vs HEAD (${esc(g.head_short)})
        </div>
      </div>
    `;

    document.querySelectorAll(".stage-card[data-jump]").forEach((card) => {
      card.addEventListener("click", () => setTab(card.dataset.jump));
    });
  }

  function renderLive(data) {
    const live = data.live;
    const totalRam = live.running_apps.reduce((sum, a) => sum + (a.total_rss_mb || 0), 0);
    el("live-header-meta").innerHTML = `<span class="pill pill-muted mono">${totalRam.toFixed(0)} MB RSS</span>`;

    const parts = [];

    if (!live.running_apps.length) {
      parts.push('<div class="empty-state">No ThoughtStream GUI apps are currently running.</div>');
    } else {
      for (const app of live.running_apps) {
        const b = app.bundle || {};
        const channel = b.channel || "standard";
        const freshnessPill =
          b.is_fresh === true
            ? '<span class="pill pill-emerald">Fresh vs source</span>'
            : b.edited_since_build_count > 0
            ? `<span class="pill pill-amber">Stale (${b.edited_since_build_count} edit${b.edited_since_build_count === 1 ? "" : "s"} behind)</span>`
            : '<span class="pill pill-muted">Unknown freshness</span>';

        const childrenHtml = app.children.length
          ? `<div class="children-list">
              ${app.children
                .map(
                  (c) => `
                  <div class="child-row">
                    <span><span class="pill pill-muted">${esc(c.role)}</span> <span class="mono">PID ${c.pid}</span></span>
                    <span class="mono">${c.rss_mb} MB · up ${esc(fmtDuration(c.uptime_sec))}</span>
                  </div>`
                )
                .join("")}
            </div>`
          : "";

        const killCmd = `kill ${app.pid}`;

        parts.push(`
          <div class="app-card channel-${esc(channel)}">
            <div class="app-card-top">
              <div>
                <div class="app-title">
                  <span class="dot ${channel === "backup" ? "dot-danger" : "dot-live"}"></span>
                  <span>${esc(b.name || app.bundle_path.split("/").pop())}</span>
                  ${channelPill(channel)}
                  ${freshnessPill}
                </div>
                <div class="app-path mono">${esc(shortHome(app.bundle_path))}</div>
              </div>
              <button class="btn btn-ghost btn-xs copy-cmd" data-cmd="${esc(killCmd)}" title="Copy kill command (does not execute)">
                Copy kill
              </button>
            </div>

            <div class="kv-grid">
              <span class="kv">PID <strong>${app.pid}</strong></span>
              <span class="kv">Version <strong>v${esc(b.version || "?")} b${esc(b.build || "?")}</strong></span>
              <span class="kv">Launched <strong>${esc(fmtTime(app.started_iso))}</strong> (${esc(fmtDuration(app.uptime_sec))})</span>
              <span class="kv">Built <strong>${esc(fmtTime(b.binary_mtime_iso))}</strong></span>
              <span class="kv">RAM <strong>${app.total_rss_mb} MB</strong></span>
              ${b.sha256_short ? `<span class="kv">SHA <span class="sha-pill" style="${shaTint(b.sha256_short)}">${esc(b.sha256_short)}</span></span>` : ""}
            </div>
            ${childrenHtml}
          </div>
        `);
      }
    }

    if (live.orphans.length) {
      const killAll = `kill ${live.orphans.map((o) => o.pid).join(" ")}`;
      parts.push(`
        <div class="orphan-box">
          <div class="orphan-header">
            <span>Orphaned Helper Processes (${live.orphans.length})</span>
            <button class="btn btn-ghost btn-xs copy-cmd" data-cmd="${esc(killAll)}">Copy kill all</button>
          </div>
          ${live.orphans
            .map(
              (o) => `
              <div class="orphan-item">
                <div class="child-row">
                  <span><span class="pill pill-rose">${esc(o.role)}</span> <strong class="mono">PID ${o.pid}</strong></span>
                  <span class="mono">${o.rss_mb} MB · started ${esc(fmtTime(o.started_iso))}</span>
                </div>
                <div class="app-path mono" style="margin-top:4px">${esc(shortHome(o.bundle_path || o.args))}</div>
              </div>`
            )
            .join("")}
        </div>
      `);
    }

    el("live-body").innerHTML = parts.join("");
    el("live-body").querySelectorAll(".copy-cmd").forEach((btn) => {
      btn.addEventListener("click", () => copyText(btn.dataset.cmd, btn.dataset.cmd));
    });
  }

  function renderBuilt(data) {
    const primary = data.bundles.filter((b) => !b.is_backup || b.is_live);
    const archivedBackups = data.bundles.filter((b) => b.is_backup && !b.is_live);

    el("built-header-meta").innerHTML = `
      <span class="pill pill-muted">${primary.length} active/primary</span>
      <span class="pill pill-muted">${archivedBackups.length} archived backups</span>
    `;

    const rows = primary
      .map((b) => {
        const liveCell = b.is_live
          ? '<span class="pill pill-emerald"><span class="dot dot-live"></span>LIVE</span>'
          : '<span class="pill pill-muted">Idle</span>';

        let freshCell = '<span class="pill pill-muted">—</span>';
        if (b.is_fresh) {
          freshCell = '<span class="pill pill-emerald">Fresh</span>';
        } else if (b.edited_since_build_count > 0) {
          const sample = (b.edited_since_build_sample || []).slice(0, 4).join(", ");
          freshCell = `<span class="pill pill-amber" title="${esc(sample)}">Stale (${b.edited_since_build_count} edit${b.edited_since_build_count === 1 ? "" : "s"})</span>`;
        }

        const symNote = b.symlink_from
          ? `<div class="app-path mono">↳ symlinked from ${esc(shortHome(b.symlink_from))}</div>`
          : "";

        const signNote = b.signing_authority
          ? esc(b.signing_authority.replace(/^Developer ID Application:\s*/, "DevID: ").replace(/^Apple Development:\s*/, "AppleDev: "))
          : esc(b.signed_status);

        return `
          <tr class="${b.is_live ? (b.is_backup ? "row-backup" : "row-live") : ""}">
            <td>
              <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                <strong>${esc(b.name)}</strong>
                ${channelPill(b.channel)}
              </div>
              <div class="app-path mono">${esc(shortHome(b.resolved_path))}</div>
              ${symNote}
            </td>
            <td class="mono">
              v${esc(b.version || "?")} <strong>b${esc(b.build || "?")}</strong>
              <div class="meta-text">${esc(b.bundle_id)}</div>
            </td>
            <td class="mono">
              ${esc(fmtTime(b.binary_mtime_iso))}
              <div class="meta-text">${esc(fmtAgo(b.binary_mtime, data.generated_at))}</div>
            </td>
            <td>
              ${b.sha256_short ? `<span class="sha-pill" style="${shaTint(b.sha256_short)}">${esc(b.sha256_short)}</span>` : "—"}
              <div class="meta-text" style="margin-top:3px">${signNote}</div>
            </td>
            <td>
              <div style="display:flex;flex-direction:column;gap:4px;align-items:flex-start">
                ${liveCell}
                ${freshCell}
              </div>
            </td>
          </tr>
        `;
      })
      .join("");

    const art = data.artifacts;
    const backupsHtml = archivedBackups.length
      ? `
      <details class="collapsible">
        <summary>
          <span>Archived Hidden Backups in ~/Applications (${archivedBackups.length})</span>
          <span class="meta-text">Newest: ${esc(fmtTime(archivedBackups[0].binary_mtime_iso))}</span>
        </summary>
        <div class="collapsible-body">
          ${archivedBackups
            .slice(0, 40)
            .map(
              (b) => `
              <div class="commit-item">
                <span class="mono">${esc(b.name)}</span>
                <span class="meta-text mono">v${esc(b.version || "?")} b${esc(b.build || "?")} · ${esc(fmtTime(b.binary_mtime_iso))}</span>
              </div>`
            )
            .join("")}
          ${archivedBackups.length > 40 ? `<div class="meta-text" style="padding-top:6px">…and ${archivedBackups.length - 40} older backups</div>` : ""}
        </div>
      </details>`
      : "";

    const friendHtml = art.friend_releases && art.friend_releases.length
      ? `<div class="artifact-chip">
           <div class="artifact-label">Latest Friend Release</div>
           <div class="artifact-val mono">${esc(art.friend_releases[0].name)}</div>
         </div>`
      : "";

    el("built-body").innerHTML = `
      <div class="table-wrap">
        <table>
          <thead>
            <tr>
              <th>Bundle</th>
              <th>Version / ID</th>
              <th>Binary Built</th>
              <th>SHA / Signing</th>
              <th>Status</th>
            </tr>
          </thead>
          <tbody>${rows}</tbody>
        </table>
      </div>
      <div class="artifact-grid">
        <div class="artifact-chip">
          <div class="artifact-label">Shared Source Cache</div>
          <div class="artifact-val mono">${esc(fmtTime(art.cache_source_mtime_iso))}</div>
        </div>
        <div class="artifact-chip">
          <div class="artifact-label">Shared SwiftBuild Cache</div>
          <div class="artifact-val mono">${esc(fmtTime(art.cache_swiftbuild_mtime_iso))}</div>
        </div>
        <div class="artifact-chip">
          <div class="artifact-label">Repo .build/release</div>
          <div class="artifact-val mono">${esc(fmtTime(art.local_release_bin_mtime_iso))}</div>
        </div>
        ${friendHtml}
      </div>
      ${backupsHtml}
    `;
  }

  function renderGit(data) {
    const g = data.git;
    const real = g.real_delta_vs_upstream;
    const raw = g.raw_vs_head;
    const filter = state.gitFilter.trim().toLowerCase();
    const latestBuildTs = data.summary.latest_build_ts;

    const matches = (p) => !filter || p.toLowerCase().includes(filter);

    const aheadHtml = g.ahead_commits.length
      ? `<div>
          <div class="section-subhead">Local commits ahead of ${esc(g.upstream)} (${g.ahead_commits.length})</div>
          ${g.ahead_commits
            .map(
              (c) => `
              <div class="commit-item">
                <span><strong class="mono">${esc(c.short_hash)}</strong> ${esc(c.subject)}</span>
                <span>
                  ${c.content_identical_to_upstream ? '<span class="pill pill-emerald">content already on upstream</span>' : '<span class="pill pill-sky">unpushed</span>'}
                </span>
              </div>`
            )
            .join("")}
        </div>`
      : "";

    const behindHtml = g.behind_commits.length
      ? `<details class="collapsible">
          <summary>
            <span>Commits on ${esc(g.upstream)} not in local HEAD (${g.behind_commits.length})</span>
            <span class="pill pill-violet">behind by ${g.behind_count}</span>
          </summary>
          <div class="collapsible-body">
            ${g.behind_commits
              .map(
                (c) => `
                <div class="commit-item">
                  <span><strong class="mono">${esc(c.short_hash)}</strong> ${esc(c.subject)} ${c.refs ? `<span class="pill pill-muted">${esc(c.refs)}</span>` : ""}</span>
                  <span class="meta-text mono">${esc(fmtTime(c.date_iso))}</span>
                </div>`
              )
              .join("")}
          </div>
        </details>`
      : "";

    let filesHtml = "";

    if (state.gitMode === "upstream") {
      const newFiles = real.local_only_new.filter((f) => matches(f.path));
      const modFiles = real.modified.filter((f) => matches(f.path));
      const noiseCount =
        real.noise_untracked_already_on_upstream.length +
        real.noise_modified_already_on_upstream.length;

      filesHtml = `
        <div class="file-group">
          <div class="file-group-header">
            <span>Local-Only New Files (not on ${esc(real.compare_ref)})</span>
            <span class="pill pill-emerald">${newFiles.length}</span>
          </div>
          <div class="file-list">
            ${
              newFiles.length
                ? newFiles
                    .map((f) => {
                      const postBuild = latestBuildTs && f.mtime && f.mtime > latestBuildTs + 1;
                      return `
                      <div class="file-row" data-diff-file="${esc(f.path)}">
                        <div class="file-row-left">
                          <span class="pill pill-emerald">NEW</span>
                          <span class="file-path mono" title="${esc(f.path)}">${esc(f.path)}</span>
                        </div>
                        <div class="file-row-right">
                          ${postBuild ? '<span class="pill pill-amber">post-build</span>' : ""}
                          <span class="meta-text mono">${esc(fmtTime(f.mtime_iso))}</span>
                        </div>
                      </div>`;
                    })
                    .join("")
                : '<div class="empty-state">No brand-new local-only files.</div>'
            }
          </div>
        </div>

        <div class="file-group">
          <div class="file-group-header">
            <span>Modified vs ${esc(real.compare_ref)}</span>
            <span class="pill pill-sky">${modFiles.length}</span>
          </div>
          <div class="file-list">
            ${
              modFiles.length
                ? modFiles
                    .map((f) => {
                      const postBuild = latestBuildTs && f.mtime && f.mtime > latestBuildTs + 1;
                      const statHtml = f.binary
                        ? '<span class="meta-text">bin</span>'
                        : `<span class="stat-add mono">+${f.added}</span> <span class="stat-del mono">-${f.deleted}</span>`;
                      return `
                      <div class="file-row" data-diff-file="${esc(f.path)}">
                        <div class="file-row-left">
                          <span class="pill pill-sky">${esc(f.status || "M")}</span>
                          <span class="file-path mono" title="${esc(f.path)}">${esc(f.path)}</span>
                        </div>
                        <div class="file-row-right">
                          ${postBuild ? '<span class="pill pill-amber">post-build</span>' : ""}
                          ${statHtml}
                          <span class="meta-text mono">${esc(fmtTime(f.mtime_iso))}</span>
                        </div>
                      </div>`;
                    })
                    .join("")
                : '<div class="empty-state">No modified files vs upstream.</div>'
            }
          </div>
        </div>

        ${
          noiseCount > 0
            ? `<details class="collapsible">
                <summary>
                  <span>Hidden Behind-HEAD Noise (already on ${esc(real.compare_ref)})</span>
                  <span class="pill pill-muted">${noiseCount} files filtered out</span>
                </summary>
                <div class="collapsible-body">
                  <div class="meta-text" style="margin-bottom:8px">
                    These files appear dirty/untracked against local HEAD (${esc(g.head_short)}) only because HEAD has not merged ${esc(real.compare_ref)}.
                  </div>
                  ${real.noise_untracked_already_on_upstream
                    .filter((f) => matches(f.path))
                    .map(
                      (f) => `<div class="commit-item"><span class="mono">${esc(f.path)}</span><span class="pill pill-muted">${f.identical_to_upstream ? "identical on upstream" : "differs"}</span></div>`
                    )
                    .join("")}
                  ${real.noise_modified_already_on_upstream
                    .filter(matches)
                    .map(
                      (p) => `<div class="commit-item"><span class="mono">${esc(p)}</span><span class="pill pill-muted">matches upstream</span></div>`
                    )
                    .join("")}
                </div>
              </details>`
            : ""
        }

        ${
          real.missing_in_worktree.length > 0
            ? `<details class="collapsible">
                <summary>
                  <span>Present on ${esc(real.compare_ref)} but absent from local worktree</span>
                  <span class="pill pill-muted">${real.missing_in_worktree.length}</span>
                </summary>
                <div class="collapsible-body">
                  ${real.missing_in_worktree
                    .filter((f) => matches(f.path))
                    .map((f) => `<div class="commit-item"><span class="mono">${esc(f.path)}</span><span class="pill pill-muted">not checked out</span></div>`)
                    .join("")}
                </div>
              </details>`
            : ""
        }
      `;
    } else {
      const modHead = raw.modified.filter((f) => matches(f.path));
      const untHead = raw.untracked.filter(matches);
      filesHtml = `
        <div class="file-group">
          <div class="file-group-header">
            <span>Raw Modified vs HEAD (${esc(g.head_short)})</span>
            <span class="pill pill-amber">${modHead.length}</span>
          </div>
          <div class="file-list">
            ${modHead
              .map(
                (f) => `
                <div class="file-row" data-diff-file="${esc(f.path)}">
                  <div class="file-row-left">
                    <span class="pill pill-amber">${esc(f.code)}</span>
                    <span class="file-path mono">${esc(f.path)}</span>
                  </div>
                </div>`
              )
              .join("")}
          </div>
        </div>
        <div class="file-group">
          <div class="file-group-header">
            <span>Raw Untracked vs HEAD</span>
            <span class="pill pill-muted">${untHead.length}</span>
          </div>
          <div class="file-list">
            ${untHead
              .map(
                (p) => `
                <div class="file-row" data-diff-file="${esc(p)}">
                  <div class="file-row-left">
                    <span class="pill pill-muted">??</span>
                    <span class="file-path mono">${esc(p)}</span>
                  </div>
                </div>`
              )
              .join("")}
          </div>
        </div>
      `;
    }

    el("git-body").innerHTML = `
      <div class="divergence-card">
        <div class="branch-diagram">
          <span class="branch-node">
            <span class="dot dot-sky"></span>
            <strong class="mono">${esc(g.branch)}</strong>
            <span class="meta-text mono">${esc(g.head_short)}</span>
          </span>
          <span class="branch-arrow mono">← ${g.ahead_count} ahead · ${g.behind_count} behind →</span>
          ${
            g.upstream
              ? `<span class="branch-node">
                  <span class="dot dot-violet"></span>
                  <strong class="mono">${esc(g.upstream)}</strong>
                  <span class="meta-text mono">${esc(g.upstream_short || "")}</span>
                </span>`
              : ""
          }
          <span class="pill pill-muted">Staged: ${raw.staged_count}</span>
          <span class="pill pill-muted">Stashes: ${g.stashes.length}</span>
          ${g.tags.length ? `<span class="pill pill-muted">Latest tag: ${esc(g.tags[0].name)}</span>` : ""}
        </div>
        ${aheadHtml}
        ${behindHtml}
      </div>
      ${filesHtml}
    `;

    el("git-body").querySelectorAll(".file-row[data-diff-file]").forEach((row) => {
      row.addEventListener("click", () => {
        openDiff(row.dataset.diffFile, state.gitMode === "head" ? "HEAD" : "upstream");
      });
    });
  }

  function renderTimeline(data) {
    el("timeline-header-meta").innerHTML = `<span class="pill pill-muted">Last 72h</span>`;

    const tlHtml = data.timeline.length
      ? `<div class="timeline-list">
          ${data.timeline
            .map(
              (ev) => `
              <div class="timeline-item">
                <span class="timeline-dot ${esc(ev.kind)}"></span>
                <div class="timeline-top">
                  <span class="timeline-label">${esc(ev.label)}</span>
                  <span class="timeline-time mono">${esc(fmtTime(ev.iso))}</span>
                </div>
                ${ev.detail ? `<div class="timeline-detail mono">${esc(shortHome(ev.detail))}</div>` : ""}
              </div>`
            )
            .join("")}
        </div>`
      : '<div class="empty-state">No events in the last 72 hours.</div>';

    const hotFilesHtml = data.newest_files.length
      ? `
      <div class="file-group">
        <div class="file-group-header">
          <span>Most Recently Edited Files</span>
          <span class="meta-text">click to diff</span>
        </div>
        <div class="file-list" style="max-height: 290px;">
          ${data.newest_files
            .slice(0, 15)
            .map(
              (f) => `
              <div class="file-row" data-diff-file="${esc(f.path)}">
                <div class="file-row-left">
                  <span class="dot ${f.edited_after_latest_build ? "dot-warn" : f.recently_active ? "dot-sky" : "dot-live"}"></span>
                  <span class="file-path mono" title="${esc(f.path)}">${esc(f.path)}</span>
                </div>
                <div class="file-row-right">
                  ${f.edited_after_latest_build ? '<span class="pill pill-amber">after build</span>' : ""}
                  <span class="meta-text mono">${esc(fmtTime(f.mtime_iso))}</span>
                </div>
              </div>`
            )
            .join("")}
        </div>
      </div>`
      : "";

    el("timeline-body").innerHTML = `${tlHtml}${hotFilesHtml}`;
    el("timeline-body").querySelectorAll(".file-row[data-diff-file]").forEach((row) => {
      row.addEventListener("click", () => openDiff(row.dataset.diffFile, "upstream"));
    });
  }

  function renderAll() {
    if (!state.data) return;
    renderHeader(state.data);
    renderAlerts(state.data);
    renderPipeline(state.data);
    renderLive(state.data);
    renderBuilt(state.data);
    renderGit(state.data);
    renderTimeline(state.data);
  }

  function setTab(tab) {
    state.activeTab = tab;
    document.querySelectorAll(".tab").forEach((btn) => {
      const active = btn.dataset.tab === tab;
      btn.classList.toggle("active", active);
      btn.setAttribute("aria-selected", active ? "true" : "false");
    });

    const main = el("main-content");
    const panels = main.querySelectorAll(".panel[data-section]");
    if (tab === "overview") {
      main.classList.remove("single-focus");
      panels.forEach((p) => p.classList.remove("hidden-section"));
    } else {
      main.classList.add("single-focus");
      panels.forEach((p) => p.classList.toggle("hidden-section", p.dataset.section !== tab));
    }
  }

  async function openDiff(filePath, base) {
    state.diffFile = filePath;
    state.diffBase = base || "upstream";
    el("diff-title").textContent = filePath;
    el("diff-subtitle").textContent = "Loading diff...";
    el("diff-content").textContent = "";
    el("diff-backdrop").classList.remove("hidden");
    el("diff-drawer").classList.remove("hidden");

    document.querySelectorAll("[data-diff-base]").forEach((btn) => {
      btn.classList.toggle("active", btn.dataset.diffBase === state.diffBase);
    });

    try {
      const res = await fetch(
        `/api/diff?file=${encodeURIComponent(filePath)}&base=${encodeURIComponent(state.diffBase)}`
      );
      const data = await res.json();
      if (data.error) {
        el("diff-subtitle").textContent = data.error;
        el("diff-content").textContent = "";
        return;
      }
      el("diff-subtitle").textContent =
        data.mode === "new_file"
          ? `New local file (${data.total_lines} lines${data.truncated ? ", showing first 400" : ""})`
          : data.empty
          ? `Identical to ${data.base}`
          : `Unified diff vs ${data.base}`;

      if (data.empty) {
        el("diff-content").innerHTML = '<span class="diff-line-ctx">No differences against this ref.</span>';
        return;
      }

      const lines = (data.content || "").split(String.fromCharCode(10));
      el("diff-content").innerHTML = lines
        .map((ln) => {
          let cls = "diff-line-ctx";
          if (ln.startsWith("+++") || ln.startsWith("---") || ln.startsWith("diff ") || ln.startsWith("index ")) {
            cls = "diff-line-meta";
          } else if (ln.startsWith("@@")) {
            cls = "diff-line-hunk";
          } else if (ln.startsWith("+")) {
            cls = "diff-line-add";
          } else if (ln.startsWith("-")) {
            cls = "diff-line-del";
          }
          return `<span class="${cls}">${esc(ln)}</span>`;
        })
        .join("");
    } catch (err) {
      el("diff-subtitle").textContent = `Error loading diff: ${err}`;
    }
  }

  function closeDiff() {
    el("diff-backdrop").classList.add("hidden");
    el("diff-drawer").classList.add("hidden");
  }

  async function refresh() {
    const btn = el("refresh-btn");
    btn.disabled = true;
    btn.textContent = "Refreshing...";
    try {
      const res = await fetch("/api/state", { cache: "no-store" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      state.data = await res.json();
      renderAll();
    } catch (err) {
      showToast(`Refresh failed: ${err.message}`);
    } finally {
      btn.disabled = false;
      btn.textContent = "Refresh";
    }
  }

  function setupAutoRefresh() {
    clearInterval(state.timerId);
    const ms = Number(el("refresh-interval").value);
    if (ms > 0) {
      state.timerId = setInterval(refresh, ms);
    }
  }

  function initTheme() {
    const saved = localStorage.getItem("ts-radar-theme") || "dark";
    document.documentElement.setAttribute("data-theme", saved);
    el("theme-btn").textContent = saved === "dark" ? "Light" : "Dark";
  }

  function toggleTheme() {
    const cur = document.documentElement.getAttribute("data-theme") || "dark";
    const next = cur === "dark" ? "light" : "dark";
    document.documentElement.setAttribute("data-theme", next);
    localStorage.setItem("ts-radar-theme", next);
    el("theme-btn").textContent = next === "dark" ? "Light" : "Dark";
  }

  // Wire up events
  document.querySelectorAll(".tab").forEach((btn) => {
    btn.addEventListener("click", () => setTab(btn.dataset.tab));
  });

  document.querySelectorAll("[data-git-mode]").forEach((btn) => {
    btn.addEventListener("click", () => {
      state.gitMode = btn.dataset.gitMode;
      document.querySelectorAll("[data-git-mode]").forEach((b) =>
        b.classList.toggle("active", b.dataset.gitMode === state.gitMode)
      );
      if (state.data) renderGit(state.data);
    });
  });

  el("git-filter").addEventListener("input", (e) => {
    state.gitFilter = e.target.value;
    if (state.data) renderGit(state.data);
  });

  document.querySelectorAll("[data-diff-base]").forEach((btn) => {
    btn.addEventListener("click", () => {
      if (state.diffFile) openDiff(state.diffFile, btn.dataset.diffBase);
    });
  });

  el("diff-close").addEventListener("click", closeDiff);
  el("diff-backdrop").addEventListener("click", closeDiff);
  document.addEventListener("keydown", (e) => {
    if (e.key === "Escape") closeDiff();
  });

  el("refresh-btn").addEventListener("click", refresh);
  el("refresh-interval").addEventListener("change", setupAutoRefresh);
  el("theme-btn").addEventListener("click", toggleTheme);

  initTheme();
  refresh();
  setupAutoRefresh();
})();
