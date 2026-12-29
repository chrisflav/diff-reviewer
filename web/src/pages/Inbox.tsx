import { useCallback } from "react";
import { Link, useLocation, useSearchParams } from "react-router-dom";
import { api, githubLink, type InboxFound, type InboxItem, type InboxReason } from "../api";
import { AgentVerdict } from "../components/AgentVerdict";
import { LabelChips } from "../components/PullRef";
import { RuleFilter, useRuleChoices } from "../components/RuleFilter";
import {
  age,
  agentFilters,
  leftOutOf,
  linesOf,
  shortReason,
  ciOf,
  inboxTabs,
  itemsOf,
  ownMoves,
  tabCounts,
  underAgentFilter,
  type InboxTab,
} from "../inbox";
import { poolText } from "../rules";
import { useLoad } from "../useLoad";
import { pullKey, rememberNav, reviewPath, type NavContext } from "../reviewNav";

/** The path of a pull request's page. */
export function pullPath(owner: string, name: string, number: number): string {
  return `/pulls/${encodeURIComponent(owner)}/${encodeURIComponent(name)}/${number}`;
}

/**
 * The list a review opened from the inbox moves on in: the tab's pull requests as shown, and the
 * inbox's address, its filters with it, to come back to.
 */
export function inboxNav(tabLabel: string, back: string, items: InboxItem[]): NavContext {
  return {
    label: `Inbox: ${tabLabel}`,
    back,
    items: items.map((i) => ({
      to: reviewPath(i.owner, i.name, i.number),
      key: pullKey(i.owner, i.name, i.number),
      title: `${i.owner}/${i.name}#${i.number} ${i.title}`,
    })),
  };
}

export function InboxPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const [params, setParams] = useSearchParams();
  const location = useLocation();
  const tab = tabOfParam(params.get("tab"));
  const rule = params.get("rule") ?? "";
  const agent = agentFilters.find((f) => f.id === params.get("agent"))?.id ?? "";
  const fetchInbox = useCallback(() => api.inbox(rule === "" ? null : rule), [rule]);
  const { choices } = useRuleChoices(false);
  const { data, error, reload } = useLoad(fetchInbox, onUnauthorized);
  const now = Date.now();

  const items = (data?.items ?? []).filter((i) => underAgentFilter(i, agent));
  const counts = tabCounts(items);
  const shown = itemsOf(items, tab);
  const leftOut = tab === "found" ? leftOutOf(items) : [];
  const troubled = (data?.repos ?? []).filter((r) => r.error !== null);
  // The repositories with a ready target, for the found tab.
  const pools = (data?.repos ?? []).flatMap((r) =>
    r.pool == null ? [] : [{ repo: `${r.owner}/${r.name}`, pool: r.pool }],
  );
  const tabLabel = inboxTabs.find((t) => t.id === tab)?.label ?? "";
  const opening = () =>
    rememberNav(
      inboxNav(tabLabel, `${location.pathname}${location.search}`, [...shown, ...leftOut]),
    );

  return (
    <>
      <h1>Inbox</h1>
      {error !== null && <p className="error">{error}</p>}
      {data?.note !== undefined && (
        <p className="notice warn-notice">{data.note}</p>
      )}
      {troubled.map((r) => (
        <p
          key={`${r.owner}/${r.name}`}
          className="notice warn-notice small-text"
        >
          {r.owner}/{r.name}: {r.error}
          {r.resetAt !== null && ` (until ${r.resetAt})`}
        </p>
      ))}

      <div className="tabs" role="tablist" aria-label="Inbox">
        {inboxTabs.map((t) => (
          <button
            key={t.id}
            type="button"
            role="tab"
            aria-selected={tab === t.id}
            className={tab === t.id ? "tab active" : "tab"}
            onClick={() =>
              setParams(
                (p) => {
                  const n = new URLSearchParams(p);
                  if (t.id === "waiting") n.delete("tab");
                  else n.set("tab", t.id);
                  return n;
                },
                { replace: true },
              )
            }
          >
            {t.label} <span className="count">{counts[t.id]}</span>
          </button>
        ))}
        <button type="button" className="ghost small" onClick={reload}>
          Reload
        </button>
      </div>
      <label className="field inline-field">
        Agent review
        <select
          value={agent}
          onChange={(e) => {
            const v = e.target.value;
            setParams(
              (p) => {
                const n = new URLSearchParams(p);
                if (v === "") n.delete("agent");
                else n.set("agent", v);
                return n;
              },
              { replace: true },
            );
          }}
        >
          <option value="">any</option>
          {agentFilters.map((f) => (
            <option key={f.id} value={f.id}>
              {f.label}
            </option>
          ))}
        </select>
      </label>
      {(choices.length > 1 || rule !== "") && (
        <RuleFilter
          value={rule}
          choices={choices}
          onChange={(v) =>
            setParams(
              (p) => {
                const n = new URLSearchParams(p);
                if (v === "") n.delete("rule");
                else n.set("rule", v);
                return n;
              },
              { replace: true },
            )
          }
        />
      )}

      {tab === "found" && pools.length > 0 && (
        <p className="mute small-text ready-pools">
          {pools.map(({ repo, pool }, i) => (
            <span key={repo}>
              {i > 0 && "; "}
              {pools.length > 1 && `${repo}: `}
              {poolText(pool)}
            </span>
          ))}
          .
        </p>
      )}
      {data === null ? (
        <p className="mute">Loading…</p>
      ) : shown.length === 0 && leftOut.length === 0 ? (
        <p className="mute">
          {agent === "" ? emptyText[tab] : "Nothing here with that agent review."}
        </p>
      ) : (
        <>
          {shown.length === 0 ? (
            <p className="mute">{emptyText[tab]}</p>
          ) : (
            <PullTable items={shown} tab={tab} now={now} onOpen={opening} />
          )}
          {leftOut.length > 0 && (
            <details className="left-out">
              <summary>
                {leftOut.length === 1
                  ? "1 no longer matches its rule"
                  : `${leftOut.length} no longer match their rule`}
              </summary>
              <PullTable items={leftOut} tab={tab} now={now} onOpen={opening} />
            </details>
          )}
        </>
      )}
    </>
  );
}

/** Pull requests as rows of the inbox. */
function PullTable({
  items,
  tab,
  now,
  onOpen,
}: {
  items: InboxItem[];
  tab: InboxTab;
  now: number;
  onOpen: () => void;
}) {
  return (
        <div className="table-scroll">
          <table className="inbox">
            <thead>
              <tr>
                <th>Pull request</th>
                {tab !== "mine" && <th>Author</th>}
                <th>{tab === "mine" ? "Waits on" : "Why"}</th>
                <th>Age</th>
                <th>CI</th>
                <th>
                  <abbr title="Threads you started that are neither resolved nor outdated">
                    Open
                  </abbr>
                </th>
              </tr>
            </thead>
            <tbody>
              {items.map((i) => (
                <Row
                  key={`${i.owner}/${i.name}#${i.number}`}
                  item={i}
                  tab={tab}
                  now={now}
                  onOpen={onOpen}
                />
              ))}
            </tbody>
          </table>
        </div>
  );
}

function Row({
  item: i,
  tab,
  now,
  onOpen,
}: {
  item: InboxItem;
  tab: InboxTab;
  now: number;
  onOpen: () => void;
}) {
  const reason = i.reasons[0];
  const ci = ciOf(i.ci);
  const when =
    tab === "waiting" || tab === "found"
      ? i.since
      : tab === "closed"
        ? i.closedAt
        : i.updatedAt;
  const lines = linesOf(i);
  return (
    <tr className={i.draft ? "draft-pr" : undefined}>
      <td>
        <span className="data mute">
          {i.owner}/{i.name}#{i.number}
        </span>{" "}
        <Link to={reviewPath(i.owner, i.name, i.number)} onClick={onOpen} title="Open the review">
          {i.title}
        </Link>{" "}
        <Link
          className="small-text mute history-link"
          to={pullPath(i.owner, i.name, i.number)}
          title="Its reviews and history"
        >
          history
        </Link>
        {githubLink(i.url) !== null && (
          <a
            className="external-mark"
            href={githubLink(i.url) ?? undefined}
            target="_blank"
            rel="noopener noreferrer"
            title="On GitHub"
            aria-label={`${i.owner}/${i.name}#${i.number} on GitHub (opens in a new tab)`}
          >
            ↗
          </a>
        )}
        {i.draft && <span className="tag">draft</span>}
        <LabelChips labels={i.labels} />
        {i.error !== null && (
          <p className="error small-text read-error">The last read from GitHub failed: {i.error}</p>
        )}
        {i.agentReview != null && (
          <div className="verdict-line">
            <AgentVerdict review={i.agentReview} pullUrlOf={i.url} />
          </div>
        )}
        {i.found != null && <FoundBy found={i.found} lines={lines} />}
        {(i.unreadNotes ?? 0) > 0 && <UnreadNotes item={i} />}
      </td>
      {tab !== "mine" && <td className="data">{i.author}</td>}
      <td>
        {tab === "mine" ? (
          <OwnWaits reasons={i.reasons} />
        ) : reason === undefined ? (
          <span className="mute">—</span>
        ) : githubLink(reason.url) !== null ? (
          <a
            href={githubLink(reason.url) ?? undefined}
            target="_blank"
            rel="noopener noreferrer"
          >
            {reason.text}
          </a>
        ) : (
          reason.text
        )}
        {tab !== "mine" && i.reasons.length > 1 && (
          <span className="mute"> (+{i.reasons.length - 1})</span>
        )}
      </td>
      <td className="data mute" title={when ?? undefined}>
        {age(when, now)}
      </td>
      <td>
        <span className={`ci ci-${ci.tone}`}>{ci.text}</span>
      </td>
      <td className="data">{i.threads.open + i.threads.replied || "—"}</td>
    </tr>
  );
}

/** Agents' notes, and replies to the operator's, on the pull request's reviews not seen yet. */
function UnreadNotes({ item }: { item: InboxItem }) {
  const n = item.unreadNotes ?? 0;
  const text = n === 1 ? "1 new from the agent" : `${n} new from the agent`;
  const what = "Notes the agent wrote you, and its replies under yours, you have not seen";
  const r = item.agentReview ?? null;
  const job = r === null ? null : (r.runFor ?? r.jobId);
  return (
    <p className="small-text unread-notes">
      {job === null ? (
        <span className="tag note-new" title={what}>
          {text}
        </span>
      ) : (
        <Link className="tag note-new" title={what} to={`/jobs/${encodeURIComponent(job)}`}>
          {text}
        </Link>
      )}
    </p>
  );
}

/**
 * What one of the operator's own pull requests waits on, each apart: what is their move marked,
 * linked to GitHub where it says where.
 */
function OwnWaits({ reasons }: { reasons: InboxReason[] }) {
  return (
    <ul className="own-waits">
      {reasons.map((r) => {
        const link = githubLink(r.url);
        const move = ownMoves.includes(r.kind);
        return (
          <li key={r.kind} className={move ? "tag own-move" : "tag"}>
            {link === null ? (
              r.text
            ) : (
              <a href={link} target="_blank" rel="noopener noreferrer">
                {r.text}
              </a>
            )}
          </li>
        );
      })}
    </ul>
  );
}

/** By what discovery found a pull request, with a picker's reason, cut unless asked for. */
function FoundBy({ found, lines }: { found: InboxFound; lines: number | null }) {
  const reason = found.pickReason === null ? null : shortReason(found.pickReason);
  return (
    <div className="found-by small-text">
      {(found.noLongerMatches ?? null) !== null && (
        <p className="warn-text">No longer matches: {found.noLongerMatches}</p>
      )}
      <span className="mute">
        {found.rule === null ? "a rule since deleted" : found.rule}
        {lines !== null && ` · ${lines} line${lines === 1 ? "" : "s"} changed`}
      </span>
      {reason !== null &&
        (reason.cut ? (
          <details>
            <summary title={found.pickReason ?? undefined}>{reason.short}</summary>
            <p>{found.pickReason}</p>
          </details>
        ) : (
          <p>{reason.short}</p>
        ))}
    </div>
  );
}

const emptyText: Record<InboxTab, string> = {
  waiting: "Nothing is waiting for you.",
  mine: "You have no open pull request in the registered repositories.",
  found: "No discovery rule or picker found a pull request for you that you are not in already.",
  requested: "No review is requested of you.",
  assigned: "Nothing is assigned to you.",
  author: "Nothing you reviewed is waiting on its author.",
  closed: "Nothing you were in was merged or closed in the last 14 days.",
};

function tabOfParam(t: string | null): InboxTab {
  return inboxTabs.some((x) => x.id === t) ? (t as InboxTab) : "waiting";
}