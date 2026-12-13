import { useEffect, useState } from "react";
import { api, type DiscoveryRule } from "../api";
import { ruleChoices, type RuleChoice } from "../rules";

/**
 * The rules of every registered repository, for a filter; empty until read (`loaded` false), or
 * if not served.
 */
export function useRuleChoices(withNone: boolean): { choices: RuleChoice[]; loaded: boolean } {
  const [rules, setRules] = useState<
    { owner: string; name: string; items: DiscoveryRule[] }[] | null
  >(null);
  useEffect(() => {
    let live = true;
    api
      .repos()
      .then((repos) =>
        Promise.all(
          repos.map((r) =>
            api
              .rules(r.owner, r.name)
              .then((x) => ({ owner: r.owner, name: r.name, items: x.items }))
              // A server older than API 1.15.0 has no rules: nothing to filter by.
              .catch(() => ({ owner: r.owner, name: r.name, items: [] })),
          ),
        ),
      )
      .then((x) => {
        if (live) setRules(x.filter((r) => r.items.length > 0));
      })
      .catch(() => {
        if (live) setRules([]);
      });
    return () => {
      live = false;
    };
  }, []);
  return { choices: ruleChoices(rules ?? [], withNone), loaded: rules !== null };
}

/** A choice of the discovery rule whose jobs are shown: "" for any. */
export function RuleFilter({
  value,
  choices,
  onChange,
}: {
  value: string;
  choices: RuleChoice[];
  onChange: (v: string) => void;
}) {
  const known = value === "" || choices.some((c) => c.value === value);
  return (
    <label className="field inline-field">
      Found by
      <select value={value} onChange={(e) => onChange(e.target.value)}>
        <option value="">any rule</option>
        {choices.map((c) => (
          <option key={c.value} value={c.value}>
            {c.label}
          </option>
        ))}
        {!known && <option value={value}>rule {value}</option>}
      </select>
    </label>
  );
}