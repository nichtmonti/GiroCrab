//! Categorisation rules (pattern and expression rules): storage, preview and application.

use std::collections::{HashMap, HashSet};

use rusqlite::{Connection, params, params_from_iter};

use super::counter_rule::RuleScope;
use super::{LIVE_BOOKINGS_SQL, Vault};
use crate::error::{CoreError, CoreResult};
use crate::i18n::tr;
use crate::models::*;
use crate::rules::{RuleRow, RuleSet};

impl Vault {
    fn rule_set(conn: &Connection, scope: RuleScope) -> CoreResult<RuleSet> {
        // Disabled rules never match; skipping them also keeps a switched-off
        // rule with an invalid pattern (e.g. imported) from breaking the set.
        let mut rules = Self::load_rules(conn)?;
        rules.retain(|r| r.enabled);
        Self::resolved_set(conn, rules, scope)
    }

    /// `rules` ready to match: counter-booking rules know their bookings.
    fn resolved_set(conn: &Connection, rules: Vec<Rule>, scope: RuleScope) -> CoreResult<RuleSet> {
        let mut set = RuleSet::new(rules)?;
        Self::resolve_counter_rules(conn, &mut set, scope)?;
        Ok(set)
    }

    /// `(category rules before it, the rule alone)` for the enabled rule at `index`.
    fn rule_and_earlier(
        conn: &Connection,
        rules: &[Rule],
        index: usize,
        scope: RuleScope,
    ) -> CoreResult<(RuleSet, RuleSet)> {
        let earlier = rules[..index]
            .iter()
            .filter(|rule| rule.enabled && rule.category_id != 0 && rules[index].category_id != 0);
        let list = earlier.chain([&rules[index]]).cloned().collect();
        Ok(Self::resolved_set(conn, list, scope)?.split_last())
    }

    /// The counter-booking rule that stands last in `rules`: new rules go before it (#3510), so a
    /// rule the user adds wins over the starter rule for transfers.
    pub(crate) fn trailing_counter_rule(rules: &[Rule]) -> Option<i64> {
        rules
            .last()
            .filter(|r| r.match_kind == MatchKind::CounterBooking)
            .map(|r| r.id)
    }

    /// Where a new rule meant for the end of the list goes when it has to stay before `trailing`.
    /// That one is never changed: a new number would be an edit and win a merge over one made on
    /// another device, such as switching the rule off. With no number free in between, the new
    /// rule shares the one of the rule before it; equal numbers run in the order of their ids.
    fn priority_before(conn: &Connection, trailing: i64, priority: i32) -> CoreResult<i32> {
        let rules = Self::load_rules(conn)?;
        // read again: the rule may have been edited since `trailing` was looked up
        let Some((last, others)) = rules
            .split_last()
            .filter(|(r, _)| r.id == trailing && r.priority <= priority)
            .filter(|(r, _)| r.match_kind == MatchKind::CounterBooking)
        else {
            return Ok(priority);
        };
        let before = others
            .last()
            .map_or(last.priority.saturating_sub(1).min(0), |r| r.priority);
        // none fits if the two last rules share a number: then the new one goes to the end
        Ok([10, 1, 0]
            .into_iter()
            .map(|step| before.saturating_add(step))
            .find(|p| *p < last.priority)
            .unwrap_or(priority))
    }

    pub(crate) fn load_rules(conn: &Connection) -> CoreResult<Vec<Rule>> {
        let mut stmt = conn.prepare(&format!(
            "SELECT r.id, r.name, IFNULL(r.category_id, 0), r.field, r.match_kind, r.pattern, r.case_sensitive,
                    r.min_amount_cents, r.max_amount_cents, {acc}, r.priority, r.enabled,
                    (SELECT count(*) FROM transactions t WHERE t.rule_id = r.id AND t.deleted_ms IS NULL),
                    r.tag_uuids
             FROM rules r WHERE r.deleted_ms IS NULL
             ORDER BY r.priority, r.id",
            acc = crate::rules::ACCOUNT_SET_SQL
        ))?;
        let live: std::collections::HashSet<i64> = conn
            .prepare("SELECT id FROM accounts WHERE deleted_ms IS NULL")?
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        let tags = crate::tags::live_tag_ids_by_uuid(conn)?;
        let rows = stmt.query_map([], |r| {
            let stored = crate::rules::parse_account_ids(&r.get::<_, rusqlite::types::Value>(9)?);
            Ok((
                stored.clone(),
                Rule {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    category_id: r.get(2)?,
                    field: RuleField::from_str(&r.get::<_, String>(3)?),
                    match_kind: match r.get::<_, String>(4)?.as_str() {
                        "regex" => MatchKind::Regex,
                        "expression" => MatchKind::Expression,
                        "counter_booking" => MatchKind::CounterBooking,
                        _ => MatchKind::Keyword,
                    },
                    pattern: r.get(5)?,
                    case_sensitive: r.get::<_, i64>(6)? != 0,
                    min_amount_cents: r.get(7)?,
                    max_amount_cents: r.get(8)?,
                    account_ids: stored,
                    priority: r.get(10)?,
                    enabled: r.get::<_, i64>(11)? != 0,
                    match_count: r.get::<_, i64>(12)? as u32,
                    tag_ids: crate::tags::rule_tag_ids(&r.get::<_, String>(13)?, &tags),
                },
            ))
        })?;
        let mut out = Vec::new();
        for row in rows {
            let (stored, mut rule) = row?;
            // Deleted accounts drop out of the restriction; a rule whose
            // accounts are all gone is hidden (as before).
            rule.account_ids.retain(|a| live.contains(a));
            if !stored.is_empty() && rule.account_ids.is_empty() {
                continue;
            }
            // a tags-only rule whose tags are all deleted does nothing: hidden too
            if rule.category_id == 0 && rule.tag_ids.is_empty() {
                continue;
            }
            out.push(rule);
        }
        Ok(out)
    }

    /// Re-runs rules over transactions that are not manually categorised, and adds
    /// the rules' tags (#580; `only_uncategorised = false` to every matching
    /// booking, otherwise to bookings whose tags were never edited).
    /// Returns the number of transactions whose category changed.
    /// Bookings of archived accounts are left alone (GiroCrab/GiroCrab#43).
    pub(crate) fn apply_rules_inner(
        conn: &Connection,
        only_uncategorised: bool,
    ) -> CoreResult<u32> {
        let (categorised, _) = Self::run_rules(conn, only_uncategorised)?;
        Ok(categorised.len() as u32)
    }

    /// `apply_rules_inner`, returning the bookings whose category changed and
    /// those that got a tag.
    fn run_rules(
        conn: &Connection,
        only_uncategorised: bool,
    ) -> CoreResult<(HashSet<i64>, HashSet<i64>)> {
        let set = Self::rule_set(conn, RuleScope::new(only_uncategorised, None))?;
        let changed = Self::categorise_by_rules(conn, &set, only_uncategorised, None)?;
        let tagged = crate::tags::tag_by_rules(conn, &set, !only_uncategorised, None)?;
        // manual loans (#36): link new bookings by expression, refresh balances
        crate::loans::apply_loan_rules(conn)?;
        // opening balances (#212): balance = opening + bookings since
        crate::opening_balance::refresh_all(conn)?;
        Ok((changed, tagged))
    }

    /// The rules after a fetch (#2957): they categorise and tag the bookings in `new`, and the
    /// loans' expressions link only those. A booking stored before changes only when a
    /// counter-booking rule pairs it or takes its pair back (#3510): the other side of a transfer
    /// may arrive days later. It is then filed as a full run would. Returns the number of
    /// bookings whose category changed.
    pub(crate) fn apply_rules_to_new(conn: &Connection, new: &HashSet<i64>) -> CoreResult<u32> {
        let set = Self::rule_set(conn, RuleScope::new(true, None))?;
        let mut ids = new.clone();
        ids.extend(set.counter_bookings());
        let changed = Self::categorise_by_rules(conn, &set, true, Some(&ids))?;
        let to_tag = new.union(&changed).copied().collect();
        crate::tags::tag_by_rules(conn, &set, false, Some(&to_tag))?;
        crate::loans::apply_loan_rules_to(conn, new)?;
        // balance = opening + bookings since, also when bookings only went (#212)
        crate::opening_balance::refresh_all(conn)?;
        Ok(changed.len() as u32)
    }

    /// The normal rule order for a split preview. Never apply rules or tag changes.
    pub(crate) fn split_rule_category(conn: &Connection, id: i64) -> CoreResult<Option<i64>> {
        let ids = HashSet::from([id]);
        let set = Self::rule_set(conn, RuleScope::new(true, Some(&ids)))?;
        let row = conn.query_row(
            &format!(
                "SELECT {} FROM transactions t JOIN accounts a ON a.id=t.account_id
             WHERE {LIVE_BOOKINGS_SQL} AND t.id=?1",
                RuleRow::COLUMNS
            ),
            [id],
            RuleRow::read,
        )?;
        Ok(set.categorise(&row.input()).map(|(_, category)| category))
    }

    /// Runs the rules over the uncategorised bookings in `ids`; their tags as on a fetch.
    pub(crate) fn apply_rules_to(conn: &Connection, ids: &HashSet<i64>) -> CoreResult<u32> {
        let set = Self::rule_set(conn, RuleScope::new(true, Some(ids)))?;
        let changed = Self::categorise_by_rules(conn, &set, true, Some(ids))?;
        crate::tags::tag_by_rules(conn, &set, false, Some(ids))?;
        // a merge can put a category next to the kept copy's split (#1662): one sweep over the ids
        if !ids.is_empty() {
            let ids: Vec<i64> = ids.iter().copied().collect();
            crate::planning::enforce_split_rules_on(
                conn,
                &format!(
                    "(SELECT transaction_id FROM transaction_splits WHERE transaction_id IN ({}))",
                    crate::vault::sql_int_list(&ids)
                ),
            )?;
        }
        Ok(changed.len() as u32)
    }

    /// Re-evaluates automatic assignments previously made by the edited rule.
    pub(crate) fn refresh_rule_categories(
        conn: &Connection,
        rules: &[Rule],
        rule_id: i64,
        category_ms: i64,
    ) -> CoreResult<HashSet<i64>> {
        let owned: HashSet<i64> = conn
            .prepare(&format!(
                "SELECT t.id FROM transactions t JOIN accounts a ON a.id = t.account_id
                 WHERE {LIVE_BOOKINGS_SQL} AND a.archived_unix IS NULL
                   AND t.category_source = 'rule' AND t.rule_id = ?1"
            ))?
            .query_map([rule_id], |row| row.get(0))?
            .collect::<Result<_, _>>()?;
        if owned.is_empty() {
            return Ok(owned);
        }
        let category_rules = Self::resolved_set(
            conn,
            rules
                .iter()
                .filter(|rule| rule.enabled && rule.category_id != 0)
                .cloned()
                .collect(),
            RuleScope::new(false, Some(&owned)),
        )?;
        let changed = Self::categorise_by_rules(conn, &category_rules, false, Some(&owned))?;
        // An explicit application supersedes older manual edits during sync.
        if !changed.is_empty() {
            conn.execute(
                "UPDATE transactions SET category_ms = MAX(category_ms, ?1)
                 WHERE id IN (SELECT value FROM json_each(?2))",
                params![category_ms, serde_json::to_string(&changed)?],
            )?;
        }
        Ok(changed)
    }

    /// `only`: restricts the run to these bookings. Returns the bookings whose
    /// category changed. The stamp of a rule result it replaces or removes goes up by one: that
    /// outranks the copy on the other devices, but no category set there by hand (#2957).
    /// `refresh_rule_categories` (rule results of given bookings) leaves the stamp to its caller.
    fn categorise_by_rules(
        conn: &Connection,
        set: &RuleSet,
        only_uncategorised: bool,
        only: Option<&HashSet<i64>>,
    ) -> CoreResult<HashSet<i64>> {
        let source_sql = if !only_uncategorised {
            "t.category_source != 'manual'".to_string()
        } else if set.released().is_empty() {
            "t.category_source = 'none'".to_string()
        } else {
            // … and what a counter-booking rule gives back (#3510)
            let released: Vec<i64> = set.released().iter().copied().collect();
            format!(
                "(t.category_source = 'none' OR t.id IN ({}))",
                super::sql_int_list(&released)
            )
        };
        // Bound as one JSON array, so a large id set can't exceed SQLite's
        // variable limit.
        let ids_json = only.map(serde_json::to_string).transpose()?;
        let ids_sql = if ids_json.is_some() {
            " AND t.id IN (SELECT value FROM json_each(?1))"
        } else {
            ""
        };
        // A split booking's categories are its splits' (#654, #877): rules give it
        // none, and drop the one they gave it before it was split.
        let mut changed: HashSet<i64> = conn
            .prepare(&format!(
                "UPDATE transactions AS t SET category_id = NULL, rule_id = NULL, category_source = 'none'
                  WHERE t.id IN (SELECT transaction_id FROM transaction_splits)
                    AND t.category_source = 'rule' AND t.deleted_ms IS NULL
                    AND t.account_id IN (SELECT id FROM accounts WHERE archived_unix IS NULL AND deleted_ms IS NULL){ids_sql}
                  RETURNING id"
            ))?
            .query_map(params_from_iter(ids_json.iter()), |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        let mut stmt = conn.prepare(&format!(
            "SELECT {}
             FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id
             WHERE a.archived_unix IS NULL AND a.deleted_ms IS NULL AND t.deleted_ms IS NULL AND {source_sql}{ids_sql}
               AND NOT EXISTS (SELECT 1 FROM transaction_splits sp WHERE sp.transaction_id = t.id)
               AND {}",
            RuleRow::COLUMNS,
            crate::connectors::advanzia::matches::CAN_CATEGORIZE
        ))?;
        let rows: Vec<RuleRow> = stmt
            .query_map(params_from_iter(ids_json), RuleRow::read)?
            .collect::<Result<_, _>>()?;
        let bump = i64::from(only_uncategorised || only.is_none());
        let mut upd_rule = conn.prepare("UPDATE transactions SET category_id = ?1, rule_id = ?2, category_source = 'rule', category_ms = category_ms + ?4 * (category_source = 'rule') WHERE id = ?3")?;
        let mut upd_none = conn.prepare("UPDATE transactions SET category_id = NULL, rule_id = NULL, category_source = 'none', category_ms = category_ms + ?2 WHERE id = ?1")?;
        for row in rows {
            match set.categorise(&row.input()) {
                Some((rule_id, cat_id)) => {
                    if row.category_id != Some(cat_id) || row.rule_id != Some(rule_id) {
                        upd_rule.execute(params![cat_id, rule_id, row.id, bump])?;
                        changed.insert(row.id);
                    }
                }
                None => {
                    if row.rule_id.is_some() {
                        upd_none.execute(params![row.id, bump])?;
                        changed.insert(row.id);
                    }
                }
            }
        }
        Ok(changed)
    }
}

#[uniffi::export]
impl Vault {
    pub fn list_rules(&self) -> Result<Vec<Rule>, CoreError> {
        let db = self.db()?;
        Self::load_rules(&db)
    }

    /// Creates (id == 0) or updates a rule. Validates the pattern first.
    pub fn save_rule(&self, rule: Rule) -> Result<i64, CoreError> {
        let trailing = Self::trailing_counter_rule(&Self::load_rules(&*self.db()?)?);
        self.save_rule_before(rule, trailing)
    }

    /// `save_rule`; a new rule stays before the rule `trailing` if that one is last.
    pub(crate) fn save_rule_before(
        &self,
        rule: Rule,
        trailing: Option<i64>,
    ) -> Result<i64, CoreError> {
        let rule = crate::rules::CompiledRule::compile_supported(rule)?.rule;
        if rule.pattern.trim().is_empty() {
            return Err(CoreError::invalid(tr("Das Suchmuster ist leer.")));
        }
        if rule.category_id == 0 && rule.tag_ids.is_empty() {
            return Err(CoreError::invalid(tr(
                "Die Regel braucht eine Kategorie oder mindestens einen Tag.",
            )));
        }
        let db = self.db()?;
        // One transaction: a rule row without its account links would read as
        // "all accounts" (`parse_account_ids`).
        let tx = db.unchecked_transaction()?;
        let tag_uuids = crate::tags::rule_tag_uuids(&tx, &rule.tag_ids)?;
        // 0 = no category (#580)
        let category = (rule.category_id != 0).then_some(rule.category_id);
        let kind = match rule.match_kind {
            MatchKind::Keyword => "keyword",
            MatchKind::Regex => "regex",
            MatchKind::Expression => "expression",
            MatchKind::CounterBooking => "counter_booking",
        };
        // Else it would silently match nothing. One whose category lost the role later can still
        // be switched off, renamed or moved.
        if rule.match_kind == MatchKind::CounterBooking
            && rule.enabled
            && Self::category_roles(&tx)?
                .get(&rule.category_id)
                .map(|r| r.0)
                != Some(CategoryRole::Neutral)
            && !tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM rules WHERE id = ?1 AND category_id IS ?2
                                AND match_kind = 'counter_booking' AND enabled = 1)",
                params![rule.id, category],
                |r| r.get::<_, bool>(0),
            )?
        {
            return Err(CoreError::invalid(tr(
                "Diese Regel braucht eine Kategorie mit der Rolle Neutral.",
            )));
        }
        let mut rule = rule;
        if let (0, Some(trailing)) = (rule.id, trailing) {
            rule.priority = Self::priority_before(&tx, trailing, rule.priority)?;
        }
        let id = if rule.id == 0 {
            tx.execute(
                "INSERT INTO rules(name, category_id, field, match_kind, pattern, case_sensitive, min_amount_cents, max_amount_cents, account_id, priority, enabled, updated_ms, tag_uuids)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)",
                params![rule.name, category, rule.field.as_str(), kind, rule.pattern, rule.case_sensitive as i64,
                        rule.min_amount_cents, rule.max_amount_cents, rule.account_ids.iter().min(), rule.priority, rule.enabled as i64,
                        crate::dates::now_ms(), tag_uuids],
            )?;
            let id = tx.last_insert_rowid();
            crate::rules::store_rule_accounts(&tx, id, &rule.account_ids)?;
            crate::sync_merge::fill_missing_uuids(&tx)?;
            id
        } else {
            tx.execute(
                "UPDATE rules SET name=?1, category_id=?2, field=?3, match_kind=?4, pattern=?5, case_sensitive=?6, min_amount_cents=?7,
                        max_amount_cents=?8, account_id=?9, priority=?10, enabled=?11, updated_ms=?13, tag_uuids=?14 WHERE id=?12",
                params![rule.name, category, rule.field.as_str(), kind, rule.pattern, rule.case_sensitive as i64,
                        rule.min_amount_cents, rule.max_amount_cents, rule.account_ids.iter().min(), rule.priority, rule.enabled as i64, rule.id,
                        crate::dates::now_ms(), tag_uuids],
            )?;
            crate::rules::store_rule_accounts(&tx, rule.id, &rule.account_ids)?;
            rule.id
        };
        tx.commit()?;
        Ok(id)
    }

    pub fn delete_rule(&self, rule_id: i64) -> Result<(), CoreError> {
        let db = self.db()?;
        let tx = db.unchecked_transaction()?;
        tx.execute("UPDATE transactions SET category_id = NULL, category_source = 'none', rule_id = NULL WHERE rule_id = ?1", [rule_id])?;
        tx.execute(
            "UPDATE rules SET deleted_ms = ?2 WHERE id = ?1 AND deleted_ms IS NULL",
            params![rule_id, crate::dates::now_ms()],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// Newest transactions (at most `limit`) the (unsaved) rule would match, for
    /// the live preview in the rule editor. Matches on the raw rows and stops at
    /// `limit`; only the hits are enriched.
    pub fn preview_rule(&self, rule: Rule, limit: u32) -> Result<Vec<Booking>, CoreError> {
        let db = self.db()?;
        let rule = Rule {
            enabled: true,
            ..rule
        };
        let set = Self::resolved_set(&db, vec![rule], RuleScope::new(false, None))?;
        let mut stmt = db.prepare(&format!(
            "SELECT {} FROM transactions t JOIN accounts a ON a.id = t.account_id
             WHERE {LIVE_BOOKINGS_SQL} ORDER BY t.booking_date DESC, t.id DESC",
            RuleRow::COLUMNS
        ))?;
        let n = limit.max(1) as usize;
        let mut ids = Vec::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            if set.rules()[0].matches(&RuleRow::borrowed_input(row)?) {
                ids.push(row.get(0)?);
                if ids.len() == n {
                    break;
                }
            }
        }
        self.bookings_by_ids(&db, &ids)
    }

    /// Per active rule that adds tags: its matching live bookings that carry all
    /// of its tags (#580; the rule list's second number). One pass over the
    /// bookings that carry at least one of those tags.
    pub fn rule_tag_counts(&self) -> Result<Vec<RuleTagCount>, CoreError> {
        let db = self.db()?;
        let mut rules = Self::load_rules(&db)?;
        rules.retain(|r| r.enabled);
        if rules.iter().all(|r| r.tag_ids.is_empty()) {
            return Ok(Vec::new());
        }
        // looking for counter bookings is slow on a large vault: only for one that adds tags
        let is_counter = |r: &Rule| r.match_kind == MatchKind::CounterBooking;
        if !rules.iter().any(|r| is_counter(r) && !r.tag_ids.is_empty()) {
            rules.retain(|r| !is_counter(r));
        }
        let set = Self::resolved_set(&db, rules, RuleScope::new(true, None))?;
        let mut counts: Vec<(i64, u32)> = set.tag_rules().map(|r| (r.id, 0)).collect();
        let mut tag_ids: Vec<i64> = set
            .tag_rules()
            .flat_map(|r| r.tag_ids.iter().copied())
            .collect();
        tag_ids.sort_unstable();
        tag_ids.dedup();
        let tag_list = super::sql_int_list(&tag_ids);
        let mut have: HashMap<i64, HashSet<i64>> = HashMap::new();
        for row in db
            .prepare(&format!(
                "SELECT transaction_id, tag_id FROM transaction_tags WHERE tag_id IN ({tag_list})"
            ))?
            .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)))?
        {
            let (b, t) = row?;
            have.entry(b).or_default().insert(t);
        }
        let mut stmt = db.prepare(&format!(
            "SELECT {} FROM transactions t JOIN accounts a ON a.id = t.account_id
             WHERE {LIVE_BOOKINGS_SQL}
               AND t.id IN (SELECT transaction_id FROM transaction_tags WHERE tag_id IN ({tag_list}))",
            RuleRow::COLUMNS
        ))?;
        let index: HashMap<i64, usize> = counts
            .iter()
            .enumerate()
            .map(|(i, (id, _))| (*id, i))
            .collect();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let id: i64 = row.get(0)?;
            let Some(carried) = have.get(&id) else {
                continue;
            };
            for rule in set.tag_rules_matching(&RuleRow::borrowed_input(row)?) {
                if rule.tag_ids.iter().all(|t| carried.contains(t)) {
                    counts[index[&rule.id]].1 += 1;
                }
            }
        }
        Ok(counts
            .into_iter()
            .map(|(rule_id, booking_count)| RuleTagCount {
                rule_id,
                booking_count,
            })
            .collect())
    }

    /// Applies just this rule to existing bookings on explicit request.
    /// Category rules with higher priority retain precedence. `only_uncategorized = false`
    /// allows replacing manually assigned categories when this rule takes precedence
    /// and re-evaluates the rule's previous automatic assignments.
    pub fn apply_rule(&self, rule_id: i64, only_uncategorized: bool) -> Result<u32, CoreError> {
        let db = self.db()?;
        let tx = db.unchecked_transaction()?;
        let rules = Self::load_rules(&tx)?;
        let now = crate::dates::now_ms();
        let mut changed = if only_uncategorized {
            HashSet::new()
        } else {
            Self::refresh_rule_categories(&tx, &rules, rule_id, now)?
        };
        let Some(index) = rules
            .iter()
            .position(|rule| rule.id == rule_id && rule.enabled)
        else {
            tx.commit()?;
            return Ok(changed.len() as u32);
        };
        let rule = &rules[index];
        let category_id = rule.category_id;
        let (higher_priority, set) =
            Self::rule_and_earlier(&tx, &rules, index, RuleScope::new(only_uncategorized, None))?;

        // Tag before categorising so both operations see the original category scope.
        let uncategorized_ids = if only_uncategorized && set.sets_tags() {
            Some(
                tx.prepare(&format!(
                    "SELECT t.id FROM transactions t JOIN accounts a ON a.id = t.account_id
                 WHERE {LIVE_BOOKINGS_SQL} AND a.archived_unix IS NULL AND t.category_id IS NULL"
                ))?
                .query_map([], |row| row.get(0))?
                .collect::<Result<HashSet<i64>, _>>()?,
            )
        } else {
            None
        };
        changed.extend(crate::tags::tag_by_rules(
            &tx,
            &set,
            true,
            uncategorized_ids.as_ref(),
        )?);

        if category_id != 0 {
            // Earlier rules are only consulted to determine precedence. This
            // operation writes categories and tags from the selected rule alone.
            let mut stmt = tx.prepare(&format!(
                "SELECT {} FROM transactions t JOIN accounts a ON a.id = t.account_id
                 WHERE {LIVE_BOOKINGS_SQL} AND a.archived_unix IS NULL
                   AND (NOT ?1 OR t.category_id IS NULL)
                   AND (?4 OR t.category_id IS NOT ?2 OR t.rule_id IS NOT ?3)
                   AND NOT EXISTS (SELECT 1 FROM transaction_splits s WHERE s.transaction_id = t.id)
                   AND {}",
                RuleRow::COLUMNS,
                crate::connectors::advanzia::matches::CAN_CATEGORIZE
            ))?;
            let mut matching = Vec::<(i64, i64)>::new();
            // a counter-booking rule can give another category than its own
            let any_category = rule.match_kind == MatchKind::CounterBooking;
            let mut rows = stmt.query(params![
                only_uncategorized,
                category_id,
                rule_id,
                any_category
            ])?;
            while let Some(row) = rows.next()? {
                let input = RuleRow::borrowed_input(row)?;
                let Some((_, category)) = set.categorise(&input) else {
                    continue;
                };
                let same = row.get::<_, Option<i64>>(10)? == Some(category)
                    && row.get::<_, Option<i64>>(11)? == Some(rule_id);
                if !same && higher_priority.categorise(&input).is_none() {
                    matching.push((input.id, category));
                }
            }
            let mut update = tx.prepare(
                "UPDATE transactions SET category_id = ?1, rule_id = ?2, category_source = 'rule',
                 category_ms = MAX(category_ms, ?3) WHERE id = ?4",
            )?;
            for (id, category) in matching {
                update.execute(params![category, rule_id, now, id])?;
                changed.insert(id);
            }
        }
        tx.commit()?;
        Ok(changed.len() as u32)
    }

    /// The bookings `rule_id` matches that `apply_rule` leaves alone, by reason (#2376), so the
    /// editor can say why nothing changed. Call it when `apply_rule` changed nothing: after a
    /// change, the bookings it just assigned count as "already applied". Tag-only rules have
    /// no category to withhold, so they skip nothing.
    pub fn rule_skipped_matches(
        &self,
        rule_id: i64,
        only_uncategorized: bool,
    ) -> Result<RuleSkips, CoreError> {
        let db = self.db()?;
        let rules = Self::load_rules(&db)?;
        let mut skips = RuleSkips::default();
        let Some(index) = rules
            .iter()
            .position(|rule| rule.id == rule_id && rule.enabled)
        else {
            return Ok(skips);
        };
        let category_id = rules[index].category_id;
        if category_id == 0 {
            return Ok(skips);
        }
        let (higher_priority, set) =
            Self::rule_and_earlier(&db, &rules, index, RuleScope::new(only_uncategorized, None))?;
        let mut stmt = db.prepare(&format!(
            "SELECT {}, a.archived_unix IS NOT NULL AS skip_archived,
                    t.category_id AS skip_category, t.rule_id AS skip_rule,
                    EXISTS (SELECT 1 FROM transaction_splits s WHERE s.transaction_id = t.id) AS skip_split
             FROM transactions t JOIN accounts a ON a.id = t.account_id
             WHERE {LIVE_BOOKINGS_SQL}",
            RuleRow::COLUMNS
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let input = RuleRow::borrowed_input(row)?;
            let Some((_, category_id)) = set.categorise(&input) else {
                continue;
            };
            let category: Option<i64> = row.get("skip_category")?;
            let by_rule: Option<i64> = row.get("skip_rule")?;
            if row.get::<_, bool>("skip_archived")? {
                skips.archived_account += 1;
            } else if row.get::<_, bool>("skip_split")? {
                skips.split += 1;
            } else if category == Some(category_id) && by_rule == Some(rule_id) {
                skips.already_applied += 1;
            } else if only_uncategorized && category.is_some() {
                skips.already_categorized += 1;
            } else if higher_priority.categorise(&input).is_some() {
                skips.higher_priority += 1;
            }
        }
        Ok(skips)
    }

    /// Runs all rules. `only_uncategorized = false` also re-evaluates
    /// transactions previously categorised by a rule (never manual ones).
    /// Also adds the rules' tags (#580; with `only_uncategorized = false` to every
    /// matching booking). Returns the bookings whose category changed or that got a tag.
    pub fn apply_rules(&self, only_uncategorized: bool) -> Result<u32, CoreError> {
        let db = self.db()?;
        let tx = db.unchecked_transaction()?;
        let (mut changed, tagged) = Self::run_rules(&tx, only_uncategorized)?;
        changed.extend(tagged);
        tx.commit()?;
        Ok(changed.len() as u32)
    }
}

#[cfg(test)]
mod expression_rule_tests {
    use super::*;

    #[test]
    fn expression_rules_round_trip_and_apply() {
        let p_dir = crate::test_support::TempDir::new("girocrab-expr");
        let p = p_dir.join("v.db");
        let v = Vault::open(p.to_string_lossy().to_string(), vec![5u8; 32]).unwrap();
        let cat = {
            let c = v.db().unwrap();
            c.execute(
                "INSERT OR IGNORE INTO account_groups(name) VALUES ('G')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO accounts(group_id, external_ref, name, iban) \
                 VALUES ((SELECT id FROM account_groups LIMIT 1), 'A1', 'Konto', 'DE02120300000000202051')",
                [],
            )
            .unwrap();
            c.execute("INSERT INTO categories(name) VALUES ('Lebensmittel')", [])
                .unwrap();
            for (ext, cp, amount) in [
                ("T1", "REWE Markt", -2350),
                ("T2", "REWE Markt", 500),
                ("T3", "Lidl", -100),
            ] {
                c.execute(
                    "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty) \
                     VALUES ((SELECT id FROM accounts LIMIT 1), ?1, '2026-01-02', ?2, ?3)",
                    params![ext, amount, cp],
                )
                .unwrap();
            }
            c.query_row(
                "SELECT id FROM categories WHERE name = 'Lebensmittel'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .unwrap()
        };
        let rule = Rule {
            id: 0,
            name: "REWE".into(),
            category_id: cat,
            field: RuleField::Any,
            match_kind: MatchKind::Expression,
            pattern: "name:REWE AND amount<0 AND local_account:DE02*".into(),
            case_sensitive: false,
            min_amount_cents: None,
            max_amount_cents: None,
            account_ids: Vec::new(),
            priority: 0,
            enabled: true,
            match_count: 0,
            tag_ids: Vec::new(),
        };
        let id = v.save_rule(rule.clone()).unwrap();
        let listed = v.list_rules().unwrap();
        let saved = listed.iter().find(|r| r.id == id).unwrap();
        assert_eq!(saved.match_kind, MatchKind::Expression);
        assert_eq!(v.preview_rule(rule.clone(), 10).unwrap().len(), 1);
        v.apply_rules(true).unwrap();
        let hits: i64 = v
            .db()
            .unwrap()
            .query_row(
                "SELECT COUNT(*) FROM transactions WHERE rule_id = ?1",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(hits, 1, "only the REWE debit");
        let err = v.save_rule(Rule {
            pattern: "reference:X".into(),
            ..rule
        });
        assert!(err.is_err(), "unsupported field can't be saved");
        let _ = std::fs::remove_file(p);
    }
}

#[cfg(test)]
mod split_rule_tests {
    use super::*;

    /// A split booking's categories are its splits' (#877): rules leave it
    /// without one of its own, also when they categorised it before the split.
    #[test]
    fn rules_leave_split_bookings_without_category() {
        let dir = crate::test_support::TempDir::new("girocrab-split-rules");
        let v = Vault::open(
            dir.join("v.db").to_string_lossy().to_string(),
            vec![5u8; 32],
        )
        .unwrap();
        let (cat, ids) = {
            let c = v.db().unwrap();
            c.execute("INSERT INTO account_groups(name) VALUES ('G')", [])
                .unwrap();
            c.execute(
                "INSERT INTO accounts(group_id, external_ref, name) VALUES ((SELECT id FROM account_groups), 'A1', 'Konto')",
                [],
            )
            .unwrap();
            c.execute("INSERT INTO categories(name) VALUES ('Lebensmittel')", [])
                .unwrap();
            let mut ids = Vec::new();
            for ext in ["T1", "T2"] {
                c.execute(
                    "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty) \
                     VALUES ((SELECT id FROM accounts), ?1, '2026-01-02', -2350, 'REWE Markt')",
                    [ext],
                )
                .unwrap();
                ids.push(c.last_insert_rowid());
            }
            let cat = c
                .query_row(
                    "SELECT id FROM categories WHERE name = 'Lebensmittel'",
                    [],
                    |r| r.get::<_, i64>(0),
                )
                .unwrap();
            (cat, ids)
        };
        let split = |id: i64| {
            v.set_transaction_splits(
                id,
                vec![
                    TransactionSplitInput {
                        uuid: None,
                        category_id: Some(cat),
                        amount_cents: -2000,
                        note: String::new(),
                    },
                    TransactionSplitInput {
                        uuid: None,
                        category_id: None,
                        amount_cents: -350,
                        note: String::new(),
                    },
                ],
            )
            .unwrap()
        };
        let source = |id: i64| -> (Option<i64>, String) {
            v.db()
                .unwrap()
                .query_row(
                    "SELECT category_id, category_source FROM transactions WHERE id = ?1",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap()
        };
        split(ids[0]);
        v.save_rule(Rule {
            id: 0,
            name: "REWE".into(),
            category_id: cat,
            field: RuleField::Any,
            match_kind: MatchKind::Keyword,
            pattern: "REWE".into(),
            case_sensitive: false,
            min_amount_cents: None,
            max_amount_cents: None,
            account_ids: Vec::new(),
            priority: 0,
            enabled: true,
            match_count: 0,
            tag_ids: Vec::new(),
        })
        .unwrap();
        v.apply_rules(false).unwrap();
        assert_eq!(
            source(ids[0]),
            (None, "none".into()),
            "split before the rule"
        );
        assert_eq!(source(ids[1]), (Some(cat), "rule".into()));
        // split after the rule categorised it: the next run takes the category off
        split(ids[1]);
        v.apply_rules(true).unwrap();
        assert_eq!(
            source(ids[1]),
            (None, "none".into()),
            "split after the rule"
        );
    }
}

#[cfg(test)]
mod multi_account_rule_tests {
    use super::*;

    #[test]
    fn rule_restricted_to_several_accounts_round_trips_and_applies() {
        let dir = crate::test_support::TempDir::new("girocrab-multi-acc");
        let p = dir.join("v.db");
        let v = Vault::open(p.to_string_lossy().to_string(), vec![6u8; 32]).unwrap();
        let (accs, cat) = {
            let c = v.db().unwrap();
            c.execute(
                "INSERT OR IGNORE INTO account_groups(name) VALUES ('G')",
                [],
            )
            .unwrap();
            let mut accs = Vec::new();
            for r in ["A1", "A2", "A3"] {
                c.execute(
                    "INSERT INTO accounts(group_id, external_ref, name) \
                     VALUES ((SELECT id FROM account_groups LIMIT 1), ?1, ?1)",
                    [r],
                )
                .unwrap();
                let id = c.last_insert_rowid();
                c.execute(
                    "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty) \
                     VALUES (?1, 'T', '2026-01-02', -100, 'REWE')",
                    [id],
                )
                .unwrap();
                accs.push(id);
            }
            c.execute("INSERT INTO categories(name) VALUES ('Lebensmittel')", [])
                .unwrap();
            (accs, c.last_insert_rowid())
        };
        let rule = Rule {
            id: 0,
            name: "REWE".into(),
            category_id: cat,
            field: RuleField::Any,
            match_kind: MatchKind::Keyword,
            pattern: "REWE".into(),
            case_sensitive: false,
            min_amount_cents: None,
            max_amount_cents: None,
            account_ids: vec![accs[1], accs[0]],
            priority: 0,
            enabled: true,
            match_count: 0,
            tag_ids: Vec::new(),
        };
        let id = v.save_rule(rule).unwrap();
        let saved = v
            .list_rules()
            .unwrap()
            .into_iter()
            .find(|r| r.id == id)
            .unwrap();
        assert_eq!(saved.account_ids, vec![accs[0], accs[1]]);
        v.apply_rules(true).unwrap();
        let hit_accounts: Vec<i64> = {
            let c = v.db().unwrap();
            let mut st = c
                .prepare(
                    "SELECT account_id FROM transactions WHERE rule_id = ?1 ORDER BY account_id",
                )
                .unwrap();
            st.query_map([id], |r| r.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        };
        assert_eq!(
            hit_accounts,
            vec![accs[0], accs[1]],
            "third account excluded"
        );
        // The column mirrors the lowest id (foreign key); the table is the truth.
        v.save_rule(Rule {
            id,
            account_ids: vec![accs[2], accs[1]],
            ..saved
        })
        .unwrap();
        let raw: i64 = v
            .db()
            .unwrap()
            .query_row("SELECT account_id FROM rules WHERE id = ?1", [id], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(raw, accs[1]);
        let listed = v.list_rules().unwrap();
        assert_eq!(listed[0].account_ids, vec![accs[1], accs[2]]);
        v.save_rule(Rule {
            account_ids: Vec::new(),
            ..listed[0].clone()
        })
        .unwrap();
        assert!(v.list_rules().unwrap()[0].account_ids.is_empty());
    }
}

#[cfg(test)]
mod preview_tests {
    use super::*;

    #[test]
    fn preview_lists_the_newest_matches_up_to_the_limit() {
        let p_dir = crate::test_support::TempDir::new("girocrab-preview");
        let p = p_dir.join("v.db");
        let v = Vault::open(p.to_string_lossy().to_string(), vec![5u8; 32]).unwrap();
        v.seed_demo_data().unwrap();
        let rule = Rule {
            id: 0,
            name: "Ausgaben".into(),
            category_id: 0,
            field: RuleField::Any,
            match_kind: MatchKind::Expression,
            pattern: "amount<0".into(),
            case_sensitive: false,
            min_amount_cents: None,
            max_amount_cents: None,
            account_ids: Vec::new(),
            priority: 0,
            enabled: false,
            match_count: 0,
            tag_ids: Vec::new(),
        };
        // Read like the booking list, newest first.
        let expenses: Vec<String> = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .iter()
            .filter(|b| b.amount_cents < 0)
            .map(|b| format!("{b:?}"))
            .collect();
        assert!(expenses.len() > 5);
        let preview = |limit| -> Vec<String> {
            let found = v.preview_rule(rule.clone(), limit).unwrap();
            found.iter().map(|b| format!("{b:?}")).collect()
        };
        assert_eq!(preview(5), expenses[..5]);
        assert_eq!(preview(0), expenses[..1], "limit 0 still shows one");
        assert_eq!(preview(10_000), expenses);
    }
}

#[cfg(test)]
mod apply_rules_to_tests {
    use super::*;

    #[test]
    fn categorises_only_the_given_live_uncategorised_bookings() {
        let dir = crate::test_support::TempDir::new("girocrab-apply-to");
        let p = dir.join("v.db");
        let v = Vault::open(p.to_string_lossy().to_string(), vec![7u8; 32]).unwrap();
        let c = v.db().unwrap();
        c.execute_batch(
            "INSERT INTO account_groups(name) VALUES ('G');
             INSERT INTO accounts(group_id, external_ref, name) VALUES (1, 'A1', 'Konto');
             INSERT INTO accounts(group_id, external_ref, name, archived_unix) VALUES (1, 'A2', 'Archiv', 1);
             INSERT INTO categories(name) VALUES ('Lebensmittel');
             INSERT INTO rules(name, category_id, field, match_kind, pattern)
                 VALUES ('REWE', 1, 'any', 'keyword', 'REWE');
             INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty,
                                      category_source, deleted_ms)
             VALUES (1, 'hit', '2026-01-02', -100, 'REWE Markt', 'none', NULL),
                    (1, 'manual', '2026-01-02', -100, 'REWE Markt', 'manual', NULL),
                    (1, 'deleted', '2026-01-02', -100, 'REWE Markt', 'none', 1),
                    (2, 'archived', '2026-01-02', -100, 'REWE Markt', 'none', NULL),
                    (1, 'outside', '2026-01-02', -100, 'REWE Markt', 'none', NULL);",
        )
        .unwrap();
        // Every booking but 'outside' (rowids follow the insert order).
        let ids = HashSet::from([1, 2, 3, 4]);

        assert_eq!(Vault::apply_rules_to(&c, &HashSet::new()).unwrap(), 0);
        assert_eq!(Vault::apply_rules_to(&c, &ids).unwrap(), 1);
        let source = |ext: &str| -> String {
            c.query_row(
                "SELECT category_source FROM transactions WHERE external_id = ?1",
                [ext],
                |r| r.get(0),
            )
            .unwrap()
        };
        assert_eq!(source("hit"), "rule");
        assert_eq!(source("manual"), "manual");
        assert_eq!(source("deleted"), "none");
        assert_eq!(source("archived"), "none");
        assert_eq!(source("outside"), "none", "not in the set");
    }
}

#[cfg(test)]
mod apply_rule_tests {
    use super::*;

    /// Applying a counter-booking rule adopts the category another one before it gives the other
    /// side (#3510), although the booking already has the rule's own.
    #[test]
    fn adopts_the_category_another_rule_gives_the_counter_booking() {
        let dir = crate::test_support::TempDir::new("girocrab-rule-counter");
        let vault = Vault::open(dir.join("v.db").to_string_lossy().into(), vec![7u8; 32]).unwrap();
        let db = vault.db().unwrap();
        db.execute_batch(
            "INSERT INTO account_groups(name) VALUES ('G');
             INSERT INTO accounts(group_id, external_ref, name) VALUES (1, 'A1', 'Giro'), (1, 'A2', 'Tagesgeld');
             INSERT INTO categories(name, role) VALUES ('Umbuchungen', 'neutral'), ('Tagesgeld', 'neutral');
             INSERT INTO rules(name, category_id, field, match_kind, pattern, priority, account_id)
             VALUES ('Tagesgeld', 2, 'any', 'counter_booking', 'Umbuchung', 10, 2),
                    ('Alle', 1, 'any', 'counter_booking', 'Umbuchung', 20, NULL);
             INSERT INTO transactions(account_id, external_id, booking_date, amount_cents,
                                      purpose, category_id, category_source, rule_id)
             VALUES (1, 'out', '2026-01-02', -5000, 'Umbuchung', 1, 'rule', 2),
                    (2, 'in', '2026-01-02', 5000, '', NULL, 'none', NULL);",
        )
        .unwrap();
        crate::rules::store_rule_accounts(&db, 1, &[2]).unwrap();
        drop(db);
        assert_eq!(vault.apply_rule(2, false).unwrap(), 1);
        let category: i64 = vault
            .db()
            .unwrap()
            .query_row(
                "SELECT category_id FROM transactions WHERE external_id = 'out'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(category, 2);
    }

    /// "Keine Buchungen geändert" while the preview lists hits (#2376): the editor can name why.
    /// Every hit is either changed by `apply_rule` or counted under one reason.
    #[test]
    fn names_why_a_matching_booking_is_left_alone() {
        let dir = crate::test_support::TempDir::new("girocrab-rule-skips");
        let vault = Vault::open(
            dir.join("v.db").to_string_lossy().to_string(),
            vec![7u8; 32],
        )
        .unwrap();
        vault
            .db()
            .unwrap()
            .execute_batch(
                "INSERT INTO account_groups(name) VALUES ('G');
             INSERT INTO accounts(group_id, external_ref, name) VALUES (1, 'A1', 'Konto');
             INSERT INTO accounts(group_id, external_ref, name, archived_unix) VALUES (1, 'A2', 'Alt', 1700000000);
             INSERT INTO categories(name) VALUES ('Neue Kategorie'), ('Bestehende Kategorie');
             INSERT INTO rules(name, category_id, field, match_kind, pattern, priority, enabled)
             VALUES ('Higher priority', 2, 'any', 'keyword', 'Priority', 10, 1),
                    ('Selected', 1, 'any', 'keyword', 'Demo', 20, 1);
             INSERT INTO transactions(account_id, external_id, booking_date, amount_cents,
                                      counterparty, category_id, category_source, rule_id)
             VALUES (2, 'archived', '2026-01-02', -100, 'Demo Archived', NULL, 'none', NULL),
                    (1, 'split', '2026-01-02', -100, 'Demo Split', NULL, 'none', NULL),
                    (1, 'same', '2026-01-02', -100, 'Demo Same', 1, 'rule', 2),
                    (1, 'manual', '2026-01-02', -100, 'Demo Manual', 2, 'manual', NULL),
                    (1, 'higher', '2026-01-02', -100, 'Demo Priority', NULL, 'none', NULL),
                    (1, 'free', '2026-01-02', -100, 'Demo Free', NULL, 'none', NULL),
                    (1, 'unmatched', '2026-01-02', -100, 'Other', NULL, 'none', NULL);
             INSERT INTO transaction_splits(transaction_id, category_id, amount_cents, uuid, position)
             VALUES (2, 2, -100, '00000000-0000-4000-8000-000000000001', 0);",
            )
            .unwrap();

        // all six hits: two change (manual, free), four stay
        let all = vault.rule_skipped_matches(2, false).unwrap();
        assert_eq!(
            all,
            RuleSkips {
                archived_account: 1,
                split: 1,
                already_applied: 1,
                already_categorized: 0,
                higher_priority: 1
            }
        );
        // only uncategorised: the manual one stays, too
        let uncategorized = vault.rule_skipped_matches(2, true).unwrap();
        assert_eq!(
            uncategorized,
            RuleSkips {
                already_categorized: 1,
                ..all.clone()
            }
        );
        assert_eq!(vault.apply_rule(2, true).unwrap(), 1);
        assert_eq!(vault.apply_rule(2, false).unwrap(), 1);
        // nothing left to change: the same four, and the two just applied count as applied
        assert_eq!(vault.apply_rule(2, false).unwrap(), 0);
        let after = vault.rule_skipped_matches(2, false).unwrap();
        assert_eq!(
            after,
            RuleSkips {
                already_applied: 3,
                ..all
            }
        );
        // an unknown or switched-off rule skips nothing
        assert_eq!(
            vault.rule_skipped_matches(99, false).unwrap(),
            RuleSkips::default()
        );
    }

    #[test]
    fn applies_one_rule_with_scope_and_precedence() {
        let dir = crate::test_support::TempDir::new("girocrab-apply-one-rule");
        let path = dir.join("v.db");
        let vault = Vault::open(path.to_string_lossy().to_string(), vec![7u8; 32]).unwrap();
        vault
            .db()
            .unwrap()
            .execute_batch(
                "INSERT INTO account_groups(name) VALUES ('G');
             INSERT INTO accounts(group_id, external_ref, name) VALUES (1, 'A1', 'Konto');
             INSERT INTO categories(name) VALUES ('Neue Kategorie'), ('Bestehende Kategorie');
             INSERT INTO rules(name, category_id, field, match_kind, pattern, priority, enabled)
             VALUES ('Higher priority', 2, 'any', 'keyword', 'Priority', 10, 1),
                    ('Selected', 1, 'any', 'keyword', 'Demo', 20, 1),
                    ('Disabled', 2, 'any', 'keyword', 'Demo', 5, 0),
                    ('Lower priority', 1, 'any', 'keyword', 'Demo', 30, 1);
             INSERT INTO transactions(account_id, external_id, booking_date, amount_cents,
                                      counterparty, category_id, category_source, rule_id)
             VALUES (1, 'empty', '2026-01-02', -100, 'Demo New', NULL, 'none', NULL),
                    (1, 'manual', '2026-01-02', -100, 'Demo Manual', 2, 'manual', NULL),
                    (1, 'split', '2026-01-02', -100, 'Demo Split', NULL, 'none', NULL),
                    (1, 'higher', '2026-01-02', -100, 'Demo Priority', 2, 'rule', 1),
                    (1, 'higher-empty', '2026-01-02', -100, 'Demo Priority', NULL, 'none', NULL),
                    (1, 'stale', '2026-01-02', -100, 'Demo Stale', 2, 'rule', 1),
                    (1, 'unmatched', '2026-01-02', -100, 'Priority Only', NULL, 'none', NULL),
                    (1, 'same-category', '2026-01-02', -100, 'Demo Same', 1, 'rule', 4);
             INSERT INTO transaction_splits(transaction_id, category_id, amount_cents, uuid, position)
             VALUES (3, 2, -100, '00000000-0000-4000-8000-000000000001', 0);",
            )
            .unwrap();
        let category = |id: &str| -> Option<i64> {
            vault
                .db()
                .unwrap()
                .query_row(
                    "SELECT category_id FROM transactions WHERE external_id = ?1",
                    [id],
                    |row| row.get(0),
                )
                .unwrap()
        };

        assert_eq!(vault.apply_rule(3, false).unwrap(), 0);
        assert_eq!(category("empty"), None);
        assert_eq!(vault.apply_rule(2, true).unwrap(), 1);
        assert_eq!(category("empty"), Some(1));
        assert_eq!(category("manual"), Some(2));
        assert_eq!(category("stale"), Some(2));

        assert_eq!(vault.apply_rule(2, false).unwrap(), 3);
        assert_eq!(vault.apply_rule(2, false).unwrap(), 0);
        vault.delete_rule(4).unwrap();
        assert_eq!(category("same-category"), Some(1));
        assert_eq!(category("manual"), Some(1));
        assert_eq!(category("stale"), Some(1));
        assert_eq!(category("higher"), Some(2));
        assert_eq!(category("higher-empty"), None);
        assert_eq!(category("unmatched"), None);
        assert_eq!(category("split"), None);
    }

    #[test]
    fn unrestricted_edit_refreshes_only_the_rules_previous_assignments() {
        let dir = crate::test_support::TempDir::new("girocrab-refresh-rule");
        let path = dir.join("v.db");
        let vault = Vault::open(path.to_string_lossy().to_string(), vec![7u8; 32]).unwrap();
        vault
            .db()
            .unwrap()
            .execute_batch(
                "INSERT INTO account_groups(name) VALUES ('G');
             INSERT INTO accounts(group_id, external_ref, name) VALUES (1, 'A1', 'Konto');
             INSERT INTO categories(name) VALUES ('Bisher'), ('Ersatz');
             INSERT INTO rules(name, category_id, field, match_kind, pattern, priority)
             VALUES ('Edited', 1, 'any', 'keyword', 'Demo', 10),
                    ('Fallback', 2, 'any', 'keyword', 'Fallback', 20);
             INSERT INTO transactions(account_id, external_id, booking_date, amount_cents,
                                      counterparty, category_id, category_source, rule_id)
             VALUES (1, 'obsolete', '2026-01-02', -100, 'Demo', 1, 'rule', 1),
                    (1, 'fallback', '2026-01-02', -100, 'Demo Fallback', 1, 'rule', 1),
                    (1, 'manual', '2026-01-02', -100, 'Demo Fallback', 1, 'manual', NULL),
                    (1, 'unrelated', '2026-01-02', -100, 'Fallback', NULL, 'none', NULL),
                    (1, 'new-match', '2026-01-02', -100, 'Other', NULL, 'none', NULL);
             UPDATE transactions SET category_ms = 200 WHERE external_id != 'new-match';",
            )
            .unwrap();
        let assignment = |id: &str| -> (Option<i64>, Option<i64>) {
            vault
                .db()
                .unwrap()
                .query_row(
                    "SELECT category_id, rule_id FROM transactions WHERE external_id = ?1",
                    [id],
                    |row| Ok((row.get(0)?, row.get(1)?)),
                )
                .unwrap()
        };
        let stamp = |id: &str| -> i64 {
            vault
                .db()
                .unwrap()
                .query_row(
                    "SELECT category_ms FROM transactions WHERE external_id = ?1",
                    [id],
                    |row| row.get(0),
                )
                .unwrap()
        };
        let mut rule = vault.list_rules().unwrap().remove(0);
        rule.pattern = "Other".into();
        vault.save_rule(rule.clone()).unwrap();

        assert_eq!(vault.apply_rule(1, true).unwrap(), 1);
        assert_eq!(assignment("obsolete"), (Some(1), Some(1)));
        assert_eq!(assignment("fallback"), (Some(1), Some(1)));
        assert_eq!(stamp("obsolete"), 200);
        assert_eq!(stamp("fallback"), 200);
        let new_match_stamp = stamp("new-match");
        assert_eq!(vault.apply_rule(1, false).unwrap(), 2);
        assert_eq!(assignment("obsolete"), (None, None));
        assert_eq!(assignment("fallback"), (Some(2), Some(2)));
        assert_eq!(assignment("manual"), (Some(1), None));
        assert_eq!(assignment("unrelated"), (None, None));
        assert_eq!(assignment("new-match"), (Some(1), Some(1)));
        let refresh_stamp = stamp("obsolete");
        assert!(
            refresh_stamp > 250,
            "supersedes an older manual edit from another device"
        );
        assert_eq!(stamp("fallback"), refresh_stamp);
        assert_eq!(stamp("manual"), 200);
        assert_eq!(stamp("unrelated"), 200);
        assert_eq!(stamp("new-match"), new_match_stamp);
        assert_eq!(vault.apply_rule(1, false).unwrap(), 0);
        assert_eq!(stamp("fallback"), refresh_stamp);
        assert_eq!(stamp("new-match"), new_match_stamp);

        rule.enabled = false;
        vault.save_rule(rule).unwrap();
        assert_eq!(vault.apply_rule(1, true).unwrap(), 0);
        assert_eq!(assignment("new-match"), (Some(1), Some(1)));
        assert_eq!(vault.apply_rule(1, false).unwrap(), 1);
        assert_eq!(assignment("new-match"), (None, None));
    }
}
