// 🤖 The Admin panel's "Reports" and "Audit log" sections (issue #578), split
// out of adminpanel.js along their section seam. render() there hands in
// the shared section kit.

export function reportsSection({ bridge, section, statusLine, flash, fitHeight }) {
  // ---- Reports (issue #578) --------------------------------------------------
  // The moderation inbox. Reports are testimony: the row shows who says what
  // about whom (decrypted from the blob sealed to THIS admin) plus the
  // repeat signals; the actions are the ladder — dismiss, warn, remove from
  // the group, remove an access level, remove from the space.
  const repSec = section("Reports", "reports");
  const repDesc = document.createElement("p");
  repDesc.style.cssText = "font-size:13px;color:var(--muted);margin:0 0 8px";
  repDesc.textContent =
    "What members flag lands here. Reports can't be verified automatically — they're one side of a story, so weigh the patterns: how often the reporter files, how often the person is named. You only see conversations you're in; members surface the rest.";
  repSec.appendChild(repDesc);
  const repList = document.createElement("div");
  repSec.appendChild(repList);
  const repStatus = statusLine(repSec);

  const fmtWhen = (ts) => new Date(ts * 1000).toLocaleString([], { dateStyle: "medium", timeStyle: "short" });

  // Queue actions append audit entries, so resolving a report repaints the
  // Audit section too (bound once that section exists below).
  let repaintAudit = () => {};

  const buildReportBox = (rep, refresh) => {
    const box = document.createElement("div");
    box.className = "admin-report" + (rep.status === "open" ? "" : " resolved");
    const head = document.createElement("div");
    head.className = "admin-report-head";
    const title = document.createElement("strong");
    const cat = rep.content && rep.content.category ? rep.content.category : "report";
    title.textContent = `${rep.reported_name} — ${cat}`;
    head.appendChild(title);
    const when = document.createElement("span");
    when.className = "admin-report-when";
    when.textContent = fmtWhen(rep.created_at);
    head.appendChild(when);
    box.appendChild(head);

    const byline = document.createElement("div");
    byline.className = "admin-report-byline";
    const repeat =
      (rep.reported_count > 1 ? ` · named in ${rep.reported_count} reports` : "") +
      (rep.reporter_count > 1 ? ` · reporter has filed ${rep.reporter_count}` : "");
    // Invite hygiene (issue #578): how the reported member got in.
    const lineage = rep.invited_by_name ? ` · invited by ${rep.invited_by_name}` : "";
    byline.textContent =
      `Reported by ${rep.reporter_name}` + (rep.thread_name ? ` in ${rep.thread_name}` : "") + repeat + lineage;
    box.appendChild(byline);

    if (rep.content) {
      if (rep.content.text) {
        const words = document.createElement("p");
        words.className = "admin-report-words";
        words.textContent = rep.content.text;
        box.appendChild(words);
      }
      for (const ev of rep.content.evidence || []) {
        const q = document.createElement("blockquote");
        q.className = "report-quote";
        const qwho = document.createElement("strong");
        qwho.textContent = (ev.name || rep.reported_name) + ": ";
        q.appendChild(qwho);
        q.appendChild(document.createTextNode(ev.text || (ev.attachments || []).join(", ")));
        box.appendChild(q);
      }
    } else if (rep.status === "open") {
      const na = document.createElement("p");
      na.className = "admin-report-words";
      na.style.fontStyle = "italic";
      // Missing content has more than one possible cause (filed before this
      // admin existed, or the reporter's tab had a stale roster at filing
      // time and silently omitted them) and the server has no reliable way
      // to tell them apart after the fact — so this stays honest rather
      // than asserting a specific one.
      na.textContent = "Not readable — its contents weren't sealed to you at filing time.";
      box.appendChild(na);
    }

    if (rep.status !== "open") {
      const done = document.createElement("div");
      done.className = "admin-report-byline";
      done.textContent = `Resolved (${rep.action || "handled"})${rep.resolved_name ? ` by ${rep.resolved_name}` : ""}`;
      box.appendChild(done);
      return box;
    }

    // The action ladder. Each performs its act, then closes the report with
    // the matching outcome so the queue and audit log tell one story.
    const acts = document.createElement("div");
    acts.className = "admin-report-actions";
    // run() resolves to: true — the deed is done, repaint the queue;
    // "keep" — nothing resolved (a cancelled confirm, or an expander now
    // waiting for input), leave the row exactly as it is; false — failure.
    const actBtn = (label, danger, run) => {
      const b = document.createElement("button");
      b.className = danger ? "danger" : "secondary";
      b.textContent = label;
      b.onclick = async () => {
        for (const x of acts.querySelectorAll("button")) x.disabled = true;
        const ok = await run();
        if (ok === "keep") {
          for (const x of acts.querySelectorAll("button")) x.disabled = false;
          return;
        }
        if (!ok) {
          for (const x of acts.querySelectorAll("button")) x.disabled = false;
          flash(repStatus, "Couldn't do that — try again.");
          return;
        }
        refresh();
      };
      acts.appendChild(b);
      return b;
    };
    // Inline expander under the buttons — details render in place (never a
    // floating dialog over content someone's reading).
    const detail = document.createElement("div");
    detail.className = "admin-report-detail";
    const openDetail = (build) => {
      detail.textContent = "";
      build(detail);
    };
    actBtn("Dismiss", false, () => bridge.resolveReport(rep.id, "dismissed"));
    actBtn("Warn…", false, async () => {
      openDetail((d) => {
        const ta = document.createElement("textarea");
        ta.rows = 3;
        ta.style.width = "100%";
        ta.value =
          "A report was filed about your behaviour here. Please keep this space welcoming — continued reports can mean removal.";
        ta.setAttribute("aria-label", `Warning to ${rep.reported_name}`);
        fitHeight(ta);
        const send = document.createElement("button");
        send.textContent = `Send warning to ${rep.reported_name}`;
        send.onclick = async () => {
          send.disabled = true;
          if (!(await bridge.warnUser(rep.reported_id, ta.value.trim(), rep.id)) ||
              !(await bridge.resolveReport(rep.id, "warned"))) {
            send.disabled = false;
            flash(repStatus, "Couldn't send the warning — try again.");
            return;
          }
          refresh();
        };
        d.append(ta, send);
        ta.focus();
      });
      return "keep"; // the expander takes it from here; report stays open
    });
    if (rep.thread_id && !rep.reported_gone) {
      actBtn("Remove from group", true, async () => {
        if (!confirm(`Remove ${rep.reported_name} from ${rep.thread_name || "that group"}?`)) return "keep";
        if (!(await bridge.removeFromThread(rep.thread_id, rep.reported_id))) return false;
        return bridge.resolveReport(rep.id, "removed_thread");
      });
    }
    if (!rep.reported_gone) {
      // The demote rung, only when they hold a level to lose (tiers tie-in).
      bridge.memberLevels(rep.reported_id).then((levels) => {
        if (!levels || !levels.length) return;
        actBtn(`Remove access level…`, true, async () => {
          openDetail((d) => {
            const sel = document.createElement("select");
            sel.setAttribute("aria-label", "Access level to remove");
            for (const l of levels) {
              const o = document.createElement("option");
              o.value = l.id;
              o.textContent = l.name;
              sel.appendChild(o);
            }
            const go = document.createElement("button");
            go.className = "danger";
            go.textContent = `Remove level from ${rep.reported_name}`;
            go.onclick = async () => {
              go.disabled = true;
              if (!(await bridge.removeFromLevel(sel.value, rep.reported_id)) ||
                  !(await bridge.resolveReport(rep.id, "demoted"))) {
                go.disabled = false;
                flash(repStatus, "Couldn't remove the level — try again.");
                return;
              }
              refresh();
            };
            d.append(sel, go);
          });
          return "keep"; // expander flow
        });
      });
      actBtn("Remove from space", true, async () => {
        if (
          !confirm(
            `Remove ${rep.reported_name} from this space? Their messages and access are deleted. This can't be undone.`,
          )
        )
          return "keep";
        if (!(await bridge.removeFromSpace(rep.reported_id))) return false;
        return bridge.resolveReport(rep.id, "removed_space");
      });
      // The top rung: removal that stays removed — their key can't come
      // back through any invite (a fresh identity still could; pausing
      // member invites is the companion move during a spam wave).
      actBtn("Remove & ban", true, async () => {
        if (
          !confirm(
            `Ban ${rep.reported_name}? They're removed from the space and can't rejoin with any invite. This can't be undone.`,
          )
        )
          return "keep";
        if (!(await bridge.banFromSpace(rep.reported_id))) return false;
        return bridge.resolveReport(rep.id, "banned");
      });
    }
    box.appendChild(acts);
    box.appendChild(detail);
    return box;
  };

  // 🤖 byItself: nobody here asked for it, a report has just come in. Not while
  // someone is halfway through a warning (asked once the answer is here, as it
  // may have been started meanwhile): sending it paints them all anyway.
  const paintReports = async (byItself) => {
    const reports = await bridge.reports();
    if (byItself && repList.querySelector(".admin-report-detail > *")) return;
    repList.textContent = "";
    if (reports === null) {
      flash(repStatus, "Couldn't load reports.");
      return;
    }
    if (!reports.length) {
      const empty = document.createElement("p");
      empty.style.cssText = "font-size:13px;color:var(--muted);margin:0";
      empty.textContent = "No reports. Quiet is good.";
      repList.appendChild(empty);
      return;
    }
    for (const rep of reports)
      repList.appendChild(
        buildReportBox(rep, () => {
          paintReports();
          repaintAudit();
        }),
      );
  };
  paintReports();

  // ---- Audit log (issue #578) -------------------------------------------------
  // Every moderation action, append-only: who did what to whom, when, off
  // which report. Actions only — any quoted words stay sealed to admin keys.
  const audSec = section("Audit log", "reports");
  const audList = document.createElement("div");
  audSec.appendChild(audList);
  const audMoreRow = document.createElement("div");
  audSec.appendChild(audMoreRow);
  const AUD_VERBS = {
    "member.removed": "removed __S__ from the space",
    "member.warned": "warned __S__",
    "thread.removed": "removed __S__ from a group",
    "level.removed": "removed an access level from __S__",
    "report.resolved": "resolved a report",
    "member.banned": "banned __S__",
    "invites.paused": "paused member invites",
    "invites.resumed": "resumed member invites",
    "joinlink.created": "created a join link",
    "joinlink.paused": "paused a join link",
    "joinlink.resumed": "resumed a join link",
    "joinlink.revoked": "deleted a join link",
    "joinlink.rotated": "gave a join link a new address",
    "join.approved": "let __S__ in from a join link",
    "join.declined": "declined a request to join",
    "admin.added": "made __S__ an admin",
    "admin.removed": "removed __S__ as an admin",
  };
  let audBefore = 0;
  const paintAudit = async (append) => {
    const entries = await bridge.audit(append ? audBefore : 0);
    if (!append) audList.textContent = "";
    if (entries === null) return;
    if (!entries.length && !append) {
      const empty = document.createElement("p");
      empty.style.cssText = "font-size:13px;color:var(--muted);margin:0";
      empty.textContent = "Nothing yet — moderation actions will be recorded here.";
      audList.appendChild(empty);
      audMoreRow.textContent = "";
      return;
    }
    for (const en of entries) {
      const row = document.createElement("div");
      row.className = "admin-audit-row";
      const self = en.action === "admin.removed" && en.actor_id === en.subject_id;
      const what = (self ? "stopped being an admin" : AUD_VERBS[en.action] || en.action).replace("__S__", en.subject_name || "a member");
      const line = document.createElement("span");
      line.textContent = `${en.actor_name} ${what}` + (en.detail && en.action === "report.resolved" ? ` (${en.detail})` : "");
      const when = document.createElement("span");
      when.className = "admin-report-when";
      when.textContent = fmtWhen(en.ts);
      row.append(line, when);
      audList.appendChild(row);
      audBefore = en.id;
    }
    audMoreRow.textContent = "";
    if (entries.length >= 100) {
      const more = document.createElement("button");
      more.className = "secondary";
      more.textContent = "Show older";
      more.onclick = () => paintAudit(true);
      audMoreRow.appendChild(more);
    }
  };
  paintAudit(false);
  repaintAudit = () => paintAudit(false);

  return () => {
    paintReports(true);
    repaintAudit();
  };
}
