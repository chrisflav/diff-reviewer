import { useCallback } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { api, githubLink, type InboxItem } from "../api";
import { LabelChips } from "../components/PullRef";
import { RuleFilter, useRuleChoices } from "../components/RuleFilter";
import {
  age,
  ciOf,
  inboxTabs,
  itemsOf,
  tabCounts,
  type InboxTab,
} from "../inbox";
import { useLoad } from "../useLoad";

/** The path of a pull request's page. */
export function pullPath(owner: string, name: string, number: number): string {
  return `/pulls/${encodeURIComponent(owner)}/${encodeURIComponent(name)}/${number}`;
}

export function InboxPage({ onUnauthorized }: { onUnauthorized: () => void }) {
  const [params, setParams] = useSearchParams();
  const tab = tabOfParam(params.get("tab"));
  const rule = params.get("rule") ?? "";
  const fetchInbox = useCallback(() => api.inbox(rule === "" ? null : rule), [rule]);
  const { choices } = useRuleChoices(false);
  const { data, error, reload } = useLoad(fetchInbox, onUnauthorized);
  const now = Date.now();

  const items = data?.items ?? [];
  const counts = tabCounts(items);
  const shown = itemsOf(items, tab);
  const troubled = (data?.repos ?? []).filter((r) => r.error !== null);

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

      {data === null ? (
        <p className="mute">Loading…</p>
      ) : shown.length === 0 ? (
        <p className="mute">{emptyText[tab]}</p>
      ) : (
        <div className="table-scroll">
          <table className="inbox">
            <thead>
              <tr>
                <th>Pull request</th>
                <th>Author</th>
                <th>Why</th>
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
              {shown.map((i) => (
                <Row
                  key={`${i.owner}/${i.name}#${i.number}`}
                  item={i}
                  tab={tab}
                  now={now}
                />
              ))}
            </tbody>
          </table>
        </div>
      )}
    </>
  );
}

function Row({
  item: i,
  tab,
  now,
}: {
  item: InboxItem;
  tab: InboxTab;
  now: number;
}) {
  const reason = i.reasons[0];
  const ci = ciOf(i.ci);
  const when =
    tab === "waiting" ? i.since : tab === "closed" ? i.closedAt : i.updatedAt;
  return (
    <tr className={i.draft ? "draft-pr" : undefined}>
      <td>
        <span className="data mute">
          {i.owner}/{i.name}#{i.number}
        </span>{" "}
        <Link to={pullPath(i.owner, i.name, i.number)}>{i.title}</Link>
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
      </td>
      <td className="data">{i.author}</td>
      <td>
        {reason === undefined ? (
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
        {i.reasons.length > 1 && (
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

const emptyText: Record<InboxTab, string> = {
  waiting: "Nothing is waiting for you.",
  requested: "No review is requested of you.",
  assigned: "Nothing is assigned to you.",
  author: "Nothing you reviewed is waiting on its author.",
  closed: "Nothing you were in was merged or closed in the last 14 days.",
};

function tabOfParam(t: string | null): InboxTab {
  return inboxTabs.some((x) => x.id === t) ? (t as InboxTab) : "waiting";
}