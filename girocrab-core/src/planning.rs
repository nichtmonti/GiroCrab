//! Personal-finance planning: monthly category budgets, split bookings,
//! period cashflow comparison and SEPA transfer templates.

use std::collections::HashMap;

use rusqlite::params;

use crate::error::CoreError;
use crate::i18n::{tr, trf};
use crate::iban::normalize_iban;
use crate::models::*;
use crate::vault::Vault;
use crate::vault::bookings::{SumsScope, sums_over_totals};

pub(crate) mod entry_sql;
pub(crate) mod parts;
mod split_ids;
pub(crate) use split_ids::migrate as stable_split_ids;

pub(crate) const PLANNING_SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS transaction_splits (
    id             INTEGER PRIMARY KEY,
    transaction_id INTEGER NOT NULL REFERENCES transactions(id) ON DELETE CASCADE,
    category_id    INTEGER REFERENCES categories(id) ON DELETE SET NULL,
    amount_cents   INTEGER NOT NULL,
    note           TEXT    NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS split_tx ON transaction_splits(transaction_id);
CREATE INDEX IF NOT EXISTS split_cat ON transaction_splits(category_id);
CREATE TABLE IF NOT EXISTS transfer_templates (
    id                   INTEGER PRIMARY KEY,
    name                 TEXT    NOT NULL,
    recipient_name       TEXT    NOT NULL,
    recipient_iban       TEXT    NOT NULL,
    recipient_bic        TEXT    NOT NULL DEFAULT '',
    default_amount_cents INTEGER,
    default_purpose      TEXT    NOT NULL DEFAULT ''
);";

/// Whether a booking in `currency` enters the sums (category totals, history, KPI tiles) of a
/// selection of `account_count` accounts (#1049, as in `balances::chosen` and #569): one account
/// counts in its own currency, several (or all) only EUR; amounts in other currencies are never
/// added to them. An empty currency is EUR.
pub(crate) fn counts_in_sums(account_count: usize, currency: &str) -> bool {
    account_count == 1 || currency.is_empty() || currency.eq_ignore_ascii_case("EUR")
}

/// SQL condition on `t` that is `counts_in_sums` for the whole selection.
pub(crate) fn sums_condition(account_count: usize) -> &'static str {
    if account_count == 1 {
        ""
    } else {
        " AND t.currency COLLATE NOCASE IN ('', 'EUR')"
    }
}

/// Whether the booking has parts.
pub(crate) fn is_split(conn: &rusqlite::Connection, id: i64) -> Result<bool, CoreError> {
    is_split_in(conn, "main", id)
}

/// [`is_split`] for an attached schema (`main`, `other`).
pub(crate) fn is_split_in(
    conn: &rusqlite::Connection,
    schema: &str,
    id: i64,
) -> Result<bool, CoreError> {
    // the schema name is only ever one of the fixed attachment names
    let mut stmt = conn.prepare_cached(&format!(
        "SELECT EXISTS(SELECT 1 FROM {schema}.transaction_splits WHERE transaction_id=?1)"
    ))?;
    Ok(stmt.query_row([id], |r| r.get(0))?)
}

/// Whether any live booking is in a currency other than EUR: the cheap check that lets the
/// "Zusätzlich" queries return at once for the many vaults that have none.
pub(crate) fn has_other_currencies(conn: &rusqlite::Connection) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM transactions WHERE deleted_ms IS NULL AND upper(currency) NOT IN ('', 'EUR'))",
        [],
        |r| r.get(0),
    )
}

impl Vault {
    /// Bookings as (category_id, amount_cents, booking_date) rows where a split
    /// booking contributes its split amounts instead of the parent category.
    /// `extra`: more columns of `t` (e.g. ", t.currency AS currency"); `condition`:
    /// more conditions on `t` (e.g. " AND t.account_id = ?1"). Both appear in both
    /// halves of the UNION, so `condition` must use numbered parameters.
    /// Amounts net linked refunds against their originals when the user chose so
    /// (`refund_offset`, #714), for links whose other booking lies in `accounts` (the
    /// aggregate's accounts, empty = all). Only this method hands out that SQL: it brings the
    /// offsets up to date with `db` first, so no aggregate can read a stale map.
    pub(crate) fn effective_sql(
        &self,
        db: &rusqlite::Connection,
        extra: &str,
        condition: &str,
        accounts: &[i64],
    ) -> Result<String, CoreError> {
        let scope = self
            .refund_offsets_ready(db)?
            .then(|| crate::refunds::scope_sql(accounts));
        Ok(effective_rows(extra, condition, scope.as_deref()))
    }
}

/// `effective_sql` with the stored amounts, whatever the refund setting (local interface).
pub(crate) fn stored_effective_sql(extra: &str, condition: &str) -> String {
    effective_rows(extra, condition, None)
}

/// `scope`: the `refund_offset` scope literal when refunds are netted, `None` for plain amounts.
/// `condition` may name the entry (`entry_sql::PART`, a part's tags, #2773).
fn effective_rows(extra: &str, condition: &str, scope: Option<&str>) -> String {
    use entry_sql::{for_part, for_whole, is_split, part_amount, whole_amount};
    let (whole, part) = (whole_amount(scope), part_amount("s", scope));
    let (whole_condition, part_condition) = (for_whole(condition), for_part(condition, "s"));
    format!(
        "(
    SELECT t.category_id AS category_id, {whole} AS amount_cents, t.booking_date AS booking_date{extra}
      FROM transactions t
     WHERE t.deleted_ms IS NULL{whole_condition}
       AND NOT {}
    UNION ALL
    SELECT s.category_id, {part}, t.booking_date{extra}
      FROM transaction_splits s JOIN transactions t ON t.id = s.transaction_id
     WHERE t.deleted_ms IS NULL{part_condition}
)",
        is_split("t")
    )
}

fn month_range(year: i32, month: u32) -> Result<(String, String), CoreError> {
    if !(1..=12).contains(&month) {
        return Err(CoreError::invalid(tr("Ungültiger Monat.")));
    }
    Ok((
        format!("{year:04}-{month:02}-01"),
        format!("{year:04}-{month:02}-31"),
    ))
}

#[uniffi::export]
impl Vault {
    // ------------------------------------------------------------ budgets

    /// Sets (or clears with `None`) the monthly budget of a category.
    pub fn set_category_budget(
        &self,
        category_id: i64,
        budget_cents: Option<i64>,
    ) -> Result<(), CoreError> {
        if budget_cents.is_some_and(|b| b <= 0) {
            return Err(CoreError::invalid(tr("Das Budget muss größer als 0 sein.")));
        }
        let db = self.db()?;
        let n = db.execute(
            "UPDATE categories SET budget_cents = ?1, budget_ms = ?3 WHERE id = ?2",
            params![budget_cents, category_id, crate::dates::now_ms()],
        )?;
        if n == 0 {
            return Err(CoreError::NotFound {
                what: trf("Kategorie {0}", &[&category_id]),
            });
        }
        Ok(())
    }

    /// Spent vs. budget for every category with a budget in the given month.
    /// Spending includes sub-categories; refunds reduce it; split bookings
    /// count with their split amounts.
    pub fn list_category_budget_progress(
        &self,
        year: i32,
        month: u32,
    ) -> Result<Vec<CategoryBudgetStatus>, CoreError> {
        let (from, to) = month_range(year, month)?;
        let db = self.db()?;
        let mut own: HashMap<Option<i64>, i64> = HashMap::new();
        {
            let mut stmt = db.prepare(&format!(
                "SELECT category_id, SUM(amount_cents) FROM {}
                 WHERE booking_date >= ?1 AND booking_date <= ?2 GROUP BY category_id",
                // budgets are amounts in EUR: other currencies are never added to them (#1049)
                self.effective_sql(&db, "", sums_condition(0), &[])?
            ))?;
            for row in stmt.query_map(params![from, to], |r| {
                Ok((r.get::<_, Option<i64>>(0)?, r.get::<_, i64>(1)?))
            })? {
                let (c, s) = row?;
                own.insert(c, s);
            }
        }
        let mut rows = Self::category_rows(&db)?;
        rows.sort_by(|a, b| a.5.cmp(&b.5).then(a.2.cmp(&b.2)));
        let mut children: HashMap<i64, Vec<i64>> = HashMap::new();
        let paths = Self::category_paths_from_rows(&rows);
        for r in &rows {
            if let Some(p) = r.1 {
                children.entry(p).or_default().push(r.0);
            }
        }
        let mut out = Vec::new();
        for r in rows.iter().filter(|r| r.6.is_some()) {
            let budget = r.6.unwrap_or(0);
            let mut stack = vec![r.0];
            let mut sum = 0i64;
            let mut guard = 0;
            while let Some(id) = stack.pop() {
                guard += 1;
                if guard > 10_000 {
                    break;
                }
                sum += own.get(&Some(id)).copied().unwrap_or(0);
                if let Some(ch) = children.get(&id) {
                    stack.extend(ch);
                }
            }
            let spent = (-sum).max(0);
            out.push(CategoryBudgetStatus {
                category_id: r.0,
                name: r.2.clone(),
                path: paths[&r.0].1.clone(),
                sf_symbol: r.3.clone(),
                color_hex: r.4.clone(),
                budget_cents: budget,
                spent_cents: spent,
                remaining_cents: budget - spent,
                percent: if budget > 0 {
                    spent as f64 * 100.0 / budget as f64
                } else {
                    0.0
                },
            });
        }
        out.sort_by(|a, b| b.percent.total_cmp(&a.percent));
        Ok(out)
    }

    // ------------------------------------------------------------- splits

    /// Replaces the splits of a booking. An empty list removes the split, except on a booking of
    /// 0 € (it exists only through its parts; that is rejected). The amounts must add up to the
    /// booking amount.
    pub fn set_transaction_splits(
        &self,
        transaction_id: i64,
        splits: Vec<TransactionSplitInput>,
    ) -> Result<(), CoreError> {
        let mut db = self.db()?;
        set_transaction_splits_on(&mut db, transaction_id, &splits, Vec::new())
    }

    /// Read draft defaults together so opening the editor never writes tags.
    pub fn split_editor_state(&self, transaction_id: i64) -> Result<SplitEditorState, CoreError> {
        let db = self.db()?;
        split_booking_amount(&db, transaction_id)?;
        let parts = read_transaction_splits(&db, transaction_id)?;
        let tags_by_uuid = crate::tags::part_tags_for_bookings(&db, &[transaction_id])?
            .into_iter()
            .map(|((_, uuid), tags)| (uuid, tags.into_iter().map(|t| t.id).collect()))
            .collect();
        Ok(SplitEditorState {
            parts,
            tags_by_uuid,
            common_tag_ids: crate::tags::common_tags(&db, transaction_id)?,
        })
    }

    /// Save draft tags and amounts in one transaction, even for parts without a UUID.
    pub fn save_tagged_splits(
        &self,
        transaction_id: i64,
        rows: Vec<TaggedSplitInput>,
    ) -> Result<(), CoreError> {
        let mut parts = Vec::with_capacity(rows.len());
        let mut edits = Vec::new();
        for (i, row) in rows.into_iter().enumerate() {
            parts.push(row.part);
            if let Some(tags) = row.tag_ids {
                edits.push((i, tags));
            }
        }
        let mut db = self.db()?;
        set_transaction_splits_on(&mut db, transaction_id, &parts, edits)
    }

    /// Removes the split of a booking and gives it `category_id` (or none), in one step: a
    /// booking has either its own category or a split (#1662). For the question the apps ask
    /// when a split booking gets a category.
    pub fn replace_split_with_category(
        &self,
        transaction_id: i64,
        category_id: Option<i64>,
    ) -> Result<(), CoreError> {
        let mut db = self.db()?;
        if split_booking_amount(&db, transaction_id)? == 0 {
            return Err(CoreError::invalid(tr(
                "Eine Splitbuchung braucht mindestens zwei Teilbeträge ungleich 0.",
            )));
        }
        let tx = db.transaction()?;
        // checked before the parts go: a failed check leaves the split as it was
        if let Some(category) = category_id {
            ensure_live_category(&tx, category)?;
        }
        store_splits(&tx, transaction_id, &[])?;
        crate::vault::bookings::write_manual_category(&tx, transaction_id, category_id)?;
        // a loan link the split took away comes back (#1662)
        crate::loans::apply_loan_rules_for(&tx, transaction_id)?;
        tx.commit()?;
        Ok(())
    }

    pub fn list_transaction_splits(
        &self,
        transaction_id: i64,
    ) -> Result<Vec<TransactionSplit>, CoreError> {
        let db = self.db()?;
        read_transaction_splits(&db, transaction_id)
    }

    // ----------------------------------------------------------- cashflow

    /// Income vs. expenses for the last `count` periods (oldest first, the
    /// current period last; empty periods are included with zeros).
    /// `account_ids` limits the sums to these accounts, so the cashflow card can
    /// follow the sidebar selection (#731); `None` or empty = all accounts.
    /// `respect_in_total`: the card as an overall money figure (#337) — only
    /// accounts of the effective total set contribute. Default `false` keeps
    /// the proof semantics of a directly requested selection (single account).
    #[uniffi::method(default(account_ids = None, respect_in_total = false))]
    pub fn cashflow_by_period(
        &self,
        granularity: PeriodGranularity,
        count: u32,
        account_ids: Option<Vec<i64>>,
        respect_in_total: bool,
    ) -> Result<Vec<PeriodCashflow>, CoreError> {
        let today = crate::dates::today();
        crate::planning::cashflow_for(
            self,
            granularity,
            count,
            account_ids.as_deref().unwrap_or_default(),
            today.year().into(),
            today.month() as u32,
            respect_in_total,
        )
    }

    /// The bookings behind a single cashflow bar, with their *net* contributions.
    /// Uses the exact visitor and eligibility rules of `cashflow_by_period`.
    #[uniffi::method(default(account_ids = None, respect_in_total = false))]
    pub fn cashflow_bookings(
        &self,
        granularity: PeriodGranularity,
        period_key: String,
        income: bool,
        account_ids: Option<Vec<i64>>,
        respect_in_total: bool,
    ) -> Result<Vec<CashflowBooking>, CoreError> {
        let (from, to) = cashflow_period_bounds(granularity, &period_key)
            .ok_or_else(|| CoreError::invalid(tr("Ungültiger Cashflow-Zeitraum.")))?;
        let ids = account_ids.unwrap_or_default();
        let db = self.db()?;
        // the whole total set, not narrowed by the selection: `filter_sql` scopes the refunds
        let scope = if respect_in_total {
            sums_over_totals(&db, ids.len())?
        } else {
            SumsScope::every_booking(ids.len())
        };
        let filter = BookingFilter {
            account_ids: ids.clone(),
            date_from: Some(from),
            date_to: Some(to),
            respect_in_total,
            ..Default::default()
        };
        let mut results = Vec::new();
        self.visit_bookings(&db, &filter, |parts, booking| {
            if !scope.counts(booking.account_id, &booking.currency) {
                return;
            }
            let mut contribution = 0i64;
            for e in parts {
                let (flow, amount) = (e.flow, e.share);
                match (income, kpi_side(flow, amount)) {
                    (true, KpiSide::Income) => {
                        contribution = contribution.saturating_add(amount);
                    }
                    (false, KpiSide::Expense) => {
                        contribution = contribution.saturating_sub(amount);
                    }
                    _ => {}
                }
            }
            // Zero-contribution bookings are not useful in the drilldown.
            if contribution != 0 {
                results.push(CashflowBooking {
                    booking,
                    contribution_cents: contribution,
                });
            }
        })?;
        // Largest contributing bookings first; refunds are visible as deductions.
        results.sort_by(|a, b| {
            b.contribution_cents
                .unsigned_abs()
                .cmp(&a.contribution_cents.unsigned_abs())
                .then_with(|| b.booking.booking_date.cmp(&a.booking.booking_date))
                .then_with(|| b.booking.id.cmp(&a.booking.id))
        });
        Ok(results)
    }

    // ---------------------------------------------------------- templates

    pub fn list_transfer_templates(&self) -> Result<Vec<TransferTemplate>, CoreError> {
        let db = self.db()?;
        let mut stmt = db.prepare(
            "SELECT id, name, recipient_name, recipient_iban, recipient_bic, default_amount_cents, default_purpose
             FROM transfer_templates ORDER BY name COLLATE NOCASE",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(TransferTemplate {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    recipient_name: r.get(2)?,
                    recipient_iban: r.get(3)?,
                    recipient_bic: r.get(4)?,
                    default_amount_cents: r.get(5)?,
                    default_purpose: r.get(6)?,
                })
            })?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(rows)
    }

    /// Inserts (`id == 0`) or updates a template; returns its id.
    pub fn save_transfer_template(&self, template: TransferTemplate) -> Result<i64, CoreError> {
        let name = template.name.trim().to_string();
        let rname = template.recipient_name.trim().to_string();
        let iban = normalize_iban(&template.recipient_iban);
        if name.is_empty() || rname.is_empty() || iban.is_empty() {
            return Err(CoreError::invalid(tr(
                "Name, Empfänger und IBAN der Vorlage dürfen nicht leer sein.",
            )));
        }
        if template.default_amount_cents.is_some_and(|c| c <= 0) {
            return Err(CoreError::invalid(tr(
                "Der Vorlagenbetrag muss größer als 0 sein.",
            )));
        }
        let db = self.db()?;
        let bic = template.recipient_bic.trim().to_uppercase();
        if template.id == 0 {
            db.execute(
                "INSERT INTO transfer_templates(name, recipient_name, recipient_iban, recipient_bic, default_amount_cents, default_purpose)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![name, rname, iban, bic, template.default_amount_cents, template.default_purpose],
            )?;
            Ok(db.last_insert_rowid())
        } else {
            let n = db.execute(
                "UPDATE transfer_templates SET name=?1, recipient_name=?2, recipient_iban=?3, recipient_bic=?4,
                    default_amount_cents=?5, default_purpose=?6 WHERE id=?7",
                params![name, rname, iban, bic, template.default_amount_cents, template.default_purpose, template.id],
            )?;
            if n == 0 {
                return Err(CoreError::NotFound {
                    what: trf("Vorlage {0}", &[&template.id]),
                });
            }
            Ok(template.id)
        }
    }

    pub fn delete_transfer_template(&self, id: i64) -> Result<(), CoreError> {
        self.db()?
            .execute("DELETE FROM transfer_templates WHERE id = ?1", [id])?;
        Ok(())
    }
}

/// Inclusive ISO date bounds for the key used by a cashflow bar.
fn cashflow_period_bounds(granularity: PeriodGranularity, key: &str) -> Option<(String, String)> {
    let valid_year = |s: &str| {
        if s.len() != 4 || !s.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        s.parse::<u32>().ok().filter(|y| (1..=9999).contains(y))
    };
    let year = valid_year(key.get(..4)?)?;
    let (start_month, end_month) = match granularity {
        PeriodGranularity::Month => {
            if key.len() != 7 || key.as_bytes().get(4) != Some(&b'-') {
                return None;
            }
            let month: u32 = key.get(5..7)?.parse().ok()?;
            if !(1..=12).contains(&month) {
                return None;
            }
            (month, month)
        }
        PeriodGranularity::Quarter => {
            if key.len() != 7 || key.get(4..6) != Some("-Q") {
                return None;
            }
            let quarter: u32 = key.get(6..7)?.parse().ok()?;
            if !(1..=4).contains(&quarter) {
                return None;
            }
            ((quarter - 1) * 3 + 1, quarter * 3)
        }
        PeriodGranularity::Year => {
            if key.len() != 4 {
                return None;
            }
            (1, 12)
        }
    };
    Some((
        format!("{year:04}-{start_month:02}-01"),
        format!("{year:04}-{end_month:02}-31"),
    ))
}

/// Testable core of [`Vault::cashflow_by_period`] with an explicit "today".
pub(crate) fn cashflow_for(
    v: &Vault,
    granularity: PeriodGranularity,
    count: u32,
    account_ids: &[i64],
    year: i32,
    month: u32,
    respect_in_total: bool,
) -> Result<Vec<PeriodCashflow>, CoreError> {
    let count = count.clamp(1, 60) as i32;
    let per_year = match granularity {
        PeriodGranularity::Month => 12i32,
        PeriodGranularity::Quarter => 4,
        PeriodGranularity::Year => 1,
    };
    let cur = match granularity {
        PeriodGranularity::Month => month as i32 - 1,
        PeriodGranularity::Quarter => (month as i32 - 1) / 3,
        PeriodGranularity::Year => 0,
    };
    let mut keys = Vec::new();
    let (mut y, mut i) = (year, cur);
    for _ in 0..count {
        keys.push(match granularity {
            PeriodGranularity::Month => format!("{y:04}-{:02}", i + 1),
            PeriodGranularity::Quarter => format!("{y:04}-Q{}", i + 1),
            PeriodGranularity::Year => format!("{y:04}"),
        });
        i -= 1;
        if i < 0 {
            i = per_year - 1;
            y -= 1;
        }
    }
    keys.reverse();
    let first = &keys[0];
    let from = match granularity {
        PeriodGranularity::Month => format!("{first}-01"),
        PeriodGranularity::Quarter => {
            let q: u32 = first
                .get(6..)
                .and_then(|x| x.parse().ok())
                .unwrap_or(1)
                .clamp(1, 4);
            format!(
                "{}-{:02}-01",
                first.get(..4).unwrap_or("1970"),
                (q - 1) * 3 + 1
            )
        }
        PeriodGranularity::Year => format!("{first}-01-01"),
    };
    // Same bookings, transfer detection and flow classification as the booking
    // list and its KPI tiles (`list_transactions` / `SelectionFlow`). In a
    // totals context (#337) the card is an overall money figure: only accounts
    // of the effective total set (own switch, group, archiving) contribute —
    // a directly requested selection (single account) is a proof view and
    // keeps its sums.
    // one guard for both reads, so a merge committing in between can never
    // combine old eligibility with new booking amounts
    let db = v.db()?;
    let scope = if respect_in_total {
        sums_over_totals(&db, account_ids.len())?
    } else {
        SumsScope::every_booking(account_ids.len())
    };
    // the same totals set scopes the netted refunds (#714): a refund on an account left out of
    // the totals does not reduce a purchase in them
    let filter = BookingFilter {
        account_ids: account_ids.to_vec(),
        date_from: Some(from),
        respect_in_total,
        ..Default::default()
    };
    let mut acc: HashMap<String, (i64, i64)> = HashMap::new();
    v.visit_bookings(&db, &filter, |parts, b| {
        // whether the booking enters the sums is the scope's (#1049, #337): other
        // currencies and, in a totals context, accounts outside the effective total set
        if !scope.counts(b.account_id, &b.currency) {
            return;
        }
        // the KPI shares: the amount, without linked refunds when they are left out;
        // a split booking's parts each with their own flow (#1662)
        let date = &b.booking_date;
        // Non-ASCII / malformed dates are skipped instead of panicking on a slice.
        let key = match granularity {
            PeriodGranularity::Month => date.get(..7).map(str::to_string),
            PeriodGranularity::Quarter => {
                let m: u32 = date
                    .get(5..7)
                    .and_then(|x| x.parse().ok())
                    .unwrap_or(1)
                    .clamp(1, 12);
                date.get(..4).map(|y| format!("{y}-Q{}", (m - 1) / 3 + 1))
            }
            PeriodGranularity::Year => date.get(..4).map(str::to_string),
        };
        let Some(key) = key else { return };
        let e = acc.entry(key).or_default();
        for entry in parts {
            match kpi_side(entry.flow, entry.share) {
                KpiSide::Income => e.0 = e.0.saturating_add(entry.share),
                // net: refunds reduce the expenses of their period
                KpiSide::Expense => e.1 = e.1.saturating_sub(entry.share),
                KpiSide::Neutral => {}
            }
        }
    })?;
    Ok(keys
        .into_iter()
        .map(|k| {
            let (income, expense) = acc.get(&k).copied().unwrap_or((0, 0));
            PeriodCashflow {
                key: k,
                income_cents: income,
                expense_cents: expense,
            }
        })
        .collect())
}

impl Vault {
    /// Read the exact booking amount and its stored splits for the split editor.
    pub fn split_editor_data(
        &self,
        transaction_id: i64,
    ) -> Result<(i64, Vec<TransactionSplit>), CoreError> {
        let db = self.db()?;
        let amount = split_booking_amount(&db, transaction_id)?;
        Ok((amount, read_transaction_splits(&db, transaction_id)?))
    }
}

fn split_booking_amount(db: &rusqlite::Connection, transaction_id: i64) -> Result<i64, CoreError> {
    db.query_row(
        "SELECT amount_cents FROM transactions WHERE id = ?1 AND deleted_ms IS NULL",
        [transaction_id],
        |row| row.get(0),
    )
    .map_err(|_| CoreError::NotFound {
        what: trf("Buchung {0}", &[&transaction_id]),
    })
}

fn read_transaction_splits(
    db: &rusqlite::Connection,
    transaction_id: i64,
) -> Result<Vec<TransactionSplit>, CoreError> {
    // parts of a deleted booking are not an edit's starting point
    let live: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM transactions WHERE id = ?1 AND deleted_ms IS NULL)",
        [transaction_id],
        |r| r.get(0),
    )?;
    if !live {
        return Ok(Vec::new());
    }
    Ok(parts::load(db, "main", parts::Of::Ids(&[transaction_id]))?
        .remove(&transaction_id)
        .unwrap_or_default()
        .into_iter()
        .map(|p| TransactionSplit {
            id: p.id,
            uuid: p.uuid,
            transaction_id,
            category_id: p.category_id,
            amount_cents: p.amount_cents,
            note: p.note,
        })
        .collect())
}

#[derive(Debug, PartialEq, Eq, uniffi::Enum)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub enum SplitDraftProblem {
    Unreadable,
    ZeroPart,
    OutOfRange,
}

#[derive(Debug, PartialEq, Eq, uniffi::Record)]
#[cfg_attr(feature = "serde", derive(serde::Serialize, serde::Deserialize))]
pub struct SplitDraft {
    /// Parsed inputs in ledger sign, for displaying an entered percentage as money.
    pub split_off_cents: Vec<Option<i64>>,
    /// Remainder in ledger sign, even when the draft has a zero part or an invalid running sum.
    pub rest_cents: Option<i64>,
    pub rest_is_negative: bool,
    pub problem: Option<SplitDraftProblem>,
    /// Ledger amounts in save order. Only present when the vault's amount rules pass.
    pub amounts_to_save: Option<Vec<i64>>,
}

/// Interpret the split-off fields and allocate the remainder to the first part.
/// An empty field previews as zero. An untouched draft has no validation hint.
pub fn calculate_split_draft(booking_cents: i64, split_off_texts: &[String]) -> SplitDraft {
    let split_off_cents = split_off_texts
        .iter()
        .map(|text| {
            if text.trim().is_empty() {
                Some(0)
            } else {
                crate::money::parse_split_part_in_ledger_sign(text, booking_cents).ok()
            }
        })
        .collect::<Vec<_>>();
    let mut draft = SplitDraft {
        split_off_cents,
        rest_cents: None,
        rest_is_negative: false,
        problem: None,
        amounts_to_save: None,
    };
    let Some(split_off) = draft
        .split_off_cents
        .iter()
        .copied()
        .collect::<Option<Vec<_>>>()
    else {
        draft.problem = Some(SplitDraftProblem::Unreadable);
        return draft;
    };

    // The remainder depends on the mathematical sum. The vault checks intermediate
    // i64 sums separately, starting with the remainder in save order.
    let rest = i128::from(booking_cents) - split_off.iter().copied().map(i128::from).sum::<i128>();
    draft.rest_cents = i64::try_from(rest).ok();
    draft.rest_is_negative = draft
        .rest_cents
        .is_some_and(|rest| rest != 0 && (rest < 0) != (booking_cents < 0));
    if split_off_texts.iter().all(|text| text.trim().is_empty()) {
        return draft;
    }

    let Some(rest) = draft.rest_cents else {
        draft.problem = Some(SplitDraftProblem::OutOfRange);
        return draft;
    };
    let amounts = std::iter::once(rest).chain(split_off).collect::<Vec<_>>();
    match check_split_amounts(booking_cents, amounts.iter().copied()) {
        Ok(()) => draft.amounts_to_save = Some(amounts),
        Err(SplitAmountError::ZeroPart) => draft.problem = Some(SplitDraftProblem::ZeroPart),
        Err(_) => draft.problem = Some(SplitDraftProblem::OutOfRange),
    }
    draft
}

/// Whether the stored amounts still add up to the booking, for the editor's warning.
pub fn split_amounts_match(booking_cents: i64, amounts: impl IntoIterator<Item = i64>) -> bool {
    amounts.into_iter().map(i128::from).sum::<i128>() == i128::from(booking_cents)
}

enum SplitAmountError {
    ZeroPart,
    Overflow,
    WrongTotal(i64),
}

fn check_split_amounts(
    amount: i64,
    mut amounts: impl ExactSizeIterator<Item = i64> + Clone,
) -> Result<(), SplitAmountError> {
    if amounts.len() < 2 || amounts.clone().any(|part| part == 0) {
        return Err(SplitAmountError::ZeroPart);
    }
    let sum = amounts
        .try_fold(0i64, i64::checked_add)
        .ok_or(SplitAmountError::Overflow)?;
    if sum != amount {
        return Err(SplitAmountError::WrongTotal(sum));
    }
    Ok(())
}

/// Replaces the splits of `transaction_id` on an open vault connection, running all
/// split validations and post-split rules in one transaction.
pub(crate) fn set_transaction_splits_on(
    db: &mut rusqlite::Connection,
    transaction_id: i64,
    splits: &[TransactionSplitInput],
    tags_by_position: Vec<(usize, Vec<i64>)>,
) -> Result<(), CoreError> {
    let amount = split_booking_amount(db, transaction_id)?;
    validate_splits(amount, splits)?;
    // a 0-€ booking exists only through its parts: removing them all would leave an empty
    // booking that no editor can save again (CodeRabbit #1851)
    if amount == 0 && splits.is_empty() {
        return Err(CoreError::invalid(tr(
            "Eine Splitbuchung braucht mindestens zwei Teilbeträge ungleich 0.",
        )));
    }
    if !splits.is_empty() {
        check_splittable(db, transaction_id)?;
    }
    let tx = db.transaction()?;
    store_splits(&tx, transaction_id, splits)?;
    // Resolve the final identities after UUID inheritance and tag normalization.
    for (position, tags) in tags_by_position {
        let uuid: String = tx.query_row(
            "SELECT uuid FROM transaction_splits WHERE transaction_id=?1 AND position=?2",
            params![transaction_id, position as i64],
            |r| r.get(0),
        )?;
        crate::tags::replace_entry_tags_in(&tx, transaction_id, &uuid, tags)?;
    }
    if !splits.is_empty() {
        // the parts carry the categories now: the booking keeps no category and no loan
        // link of its own (#1662); only this booking changed, not every split booking
        enforce_split_rules_for(&tx, transaction_id)?;
    } else {
        // a loan link the split took away comes back
        crate::loans::apply_loan_rules_for(&tx, transaction_id)?;
    }
    tx.commit()?;
    Ok(())
}

pub(crate) fn validate_splits(
    amount: i64,
    splits: &[TransactionSplitInput],
) -> Result<(), CoreError> {
    if splits.is_empty() {
        return Ok(());
    }
    check_split_amounts(amount, splits.iter().map(|s| s.amount_cents)).map_err(|err| match err {
        SplitAmountError::ZeroPart => CoreError::invalid(tr(
            "Eine Splitbuchung braucht mindestens zwei Teilbeträge ungleich 0.",
        )),
        SplitAmountError::Overflow => CoreError::invalid(tr("Die Teilbeträge sind zu groß.")),
        SplitAmountError::WrongTotal(sum) => CoreError::invalid(trf(
            "Die Teilbeträge ({0} ¢) ergeben nicht den Buchungsbetrag ({1} ¢).",
            &[&sum, &amount],
        )),
    })
}

/// Replaces the splits of booking `id`, retaining the identities of kept parts,
/// and stamps `splits_ms`. The amounts are the caller's to check.
pub(crate) fn store_splits(
    conn: &rusqlite::Connection,
    id: i64,
    lines: &[TransactionSplitInput],
) -> Result<(), CoreError> {
    for category in lines.iter().filter_map(|l| l.category_id) {
        ensure_live_category(conn, category)?;
    }
    // a part the edit adds gets the tags every entry had so far: splitting a tagged booking
    // changes no tag's sum (#2773)
    let common_tags = crate::tags::common_tags(conn, id)?;
    let existing = conn
        .prepare_cached("SELECT uuid FROM transaction_splits WHERE transaction_id=?1")?
        .query_map([id], |r| r.get::<_, String>(0))?
        .collect::<Result<std::collections::HashSet<_>, _>>()?;
    let mut kept = std::collections::HashSet::new();
    let mut uuids = Vec::with_capacity(lines.len());
    for line in lines {
        let uuid = match &line.uuid {
            Some(uuid) if existing.contains(uuid) && kept.insert(uuid.clone()) => uuid.clone(),
            Some(_) => {
                return Err(CoreError::invalid(tr(
                    "Die Teilbuchung existiert nicht oder wurde mehrfach angegeben.",
                )));
            }
            None => uuid::Uuid::new_v4().to_string(),
        };
        uuids.push(uuid);
    }
    let referenced = conn
        .prepare_cached(
            "SELECT s.uuid, s.amount_cents,
                    EXISTS(SELECT 1 FROM refund_links l
                            WHERE (l.deleted_ms IS NULL OR (NOT l.moved AND l.unlink_id != ''))
                              AND ((l.refund_id=s.transaction_id AND l.refund_part=s.uuid)
                                OR (l.original_id=s.transaction_id AND l.original_part=s.uuid)))
                    OR EXISTS(SELECT 1 FROM loan_links l
                               WHERE l.transaction_id = s.transaction_id AND l.part_uuid = s.uuid
                                 AND l.source != 'excluded'),
                    EXISTS(SELECT 1 FROM loan_links l
                            WHERE l.transaction_id = s.transaction_id AND l.part_uuid = s.uuid
                              AND l.source != 'excluded')
               FROM transaction_splits s WHERE s.transaction_id=?1",
        )?
        .query_map([id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, bool>(2)?,
                r.get::<_, bool>(3)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    let old_loan_amounts: std::collections::HashMap<String, i64> = referenced
        .iter()
        .filter(|(_, _, _, has_loan)| *has_loan)
        .map(|(uuid, amount, _, _)| (uuid.clone(), *amount))
        .collect();
    // all removed parts compete for an inheritance, referenced or not (ADR 0004): another removed
    // part of the same amount makes it ambiguous
    let mut removed = std::collections::HashMap::<i64, Vec<(String, bool)>>::new();
    for (uuid, amount, referenced, _) in referenced {
        if !kept.contains(&uuid) {
            removed.entry(amount).or_default().push((uuid, referenced));
        }
    }
    let mut added = std::collections::HashMap::<i64, Vec<usize>>::new();
    for (position, line) in lines.iter().enumerate().filter(|(_, l)| l.uuid.is_none()) {
        added.entry(line.amount_cents).or_default().push(position);
    }
    for (amount, old) in removed {
        if let ([(uuid, true)], Some(new)) = (old.as_slice(), added.get(&amount))
            && let [position] = new.as_slice()
        {
            uuids[*position] = uuid.clone();
            kept.insert(uuid.clone());
        }
    }
    let mut loans_changed = false;
    let dropped: Vec<String> = existing.difference(&kept).cloned().collect();
    for uuid in &dropped {
        conn.execute("DELETE FROM transaction_splits WHERE uuid=?1", [uuid])?;
        if old_loan_amounts.contains_key(uuid) {
            loans_changed = true;
        }
        conn.execute(
            "DELETE FROM loan_links WHERE transaction_id = ?1 AND part_uuid = ?2",
            params![id, uuid],
        )?;
    }
    let mut insert = conn.prepare_cached(
        "INSERT INTO transaction_splits(transaction_id, category_id, amount_cents, note, uuid, position) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(uuid) DO UPDATE SET category_id=excluded.category_id, amount_cents=excluded.amount_cents, note=excluded.note, position=excluded.position",
    )?;
    let added: Vec<String> = uuids
        .iter()
        .filter(|u| !existing.contains(*u))
        .cloned()
        .collect();
    for (position, (line, uuid)) in lines.iter().zip(uuids).enumerate() {
        if old_loan_amounts
            .get(&uuid)
            .is_some_and(|&old| old != line.amount_cents)
        {
            loans_changed = true;
        }
        insert.execute(params![
            id,
            line.category_id,
            line.amount_cents,
            line.note.trim(),
            uuid,
            position as i64
        ])?;
    }
    conn.prepare_cached(
        "UPDATE transactions SET splits_ms = MAX(splits_ms + 1, ?2) WHERE id = ?1",
    )?
    .execute(params![id, crate::dates::now_ms()])?;
    // links added or dropped by the edit
    let mut tags_changed = 0;
    for uuid in &added {
        tags_changed += crate::tags::tag_part(conn, id, uuid, &common_tags)?;
    }
    // removed parts drop their tags; without parts the booking keeps them all
    if !lines.is_empty() {
        for uuid in &dropped {
            tags_changed += conn.execute(
                "DELETE FROM transaction_tags WHERE transaction_id = ?1 AND part_uuid = ?2",
                params![id, uuid],
            )?;
        }
    }
    if crate::tags::normalize_part_tags(conn, Some(id))? || tags_changed > 0 {
        crate::tags::stamp_tags(conn, id)?;
    }
    if loans_changed {
        crate::loans::refresh_all(conn)?;
    }
    Ok(())
}

/// Gives the parts of booking `id` UUIDs derived from the booking's sync key and each part's
/// content (category, amount, note, occurrence) with the recipe of the schema 39 backfill: an
/// import that creates the same parts on two devices, or before and after the upgrade on
/// another device, gives them the same identities. A UUID already taken
/// elsewhere keeps the random one; a UUID a refund or loan link names is kept, so the
/// link still finds its part after a reimport.
pub(crate) fn derive_split_uuids(conn: &rusqlite::Connection, id: i64) -> Result<(), CoreError> {
    let identity = split_ids::booking_identity(conn, id)?;
    let parts: Vec<(String, i64, String, Option<String>)> = conn
        .prepare_cached(
            "SELECT s.uuid, s.amount_cents, s.note, c.uuid FROM transaction_splits s
               LEFT JOIN categories c ON c.id = s.category_id
              WHERE s.transaction_id = ?1 ORDER BY s.position, s.id",
        )?
        .query_map([id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?
        .collect::<Result<_, _>>()?;
    let mut occurrences = HashMap::new();
    for (uuid, amount, note, category) in parts {
        let occurrence = occurrences
            .entry((category.clone(), amount, note.clone()))
            .or_insert(0u64);
        let stable = split_ids::part_uuid(&identity, &category, amount, &note, *occurrence);
        *occurrence += 1;
        conn.execute(
            "UPDATE OR IGNORE transaction_splits SET uuid = ?2 WHERE transaction_id = ?1 AND uuid = ?3
               AND NOT EXISTS (SELECT 1 FROM refund_links l
                                WHERE (l.refund_id = ?1 AND l.refund_part = ?3)
                                   OR (l.original_id = ?1 AND l.original_part = ?3))
               AND NOT EXISTS (SELECT 1 FROM loan_links l
                                WHERE l.transaction_id = ?1 AND l.part_uuid = ?3)",
            params![id, stable, uuid],
        )?;
        if conn.changes() > 0 {
            crate::tags::rename_part(conn, id, &uuid, &stable)?;
        }
    }
    Ok(())
}

/// Why `transaction_id` can't be split, if it can't (#1662): a booking the bank has not booked
/// yet changes or disappears with the booked one, and a payment linked to a loan by hand counts
/// as one whole loan payment (part-level loan links on an already-split booking stay editable,
/// #2345).
pub(crate) fn check_splittable(
    conn: &rusqlite::Connection,
    transaction_id: i64,
) -> Result<(), CoreError> {
    let (pending, loan): (bool, bool) = conn.query_row(
        &format!(
            "SELECT COALESCE({}, 0), EXISTS(SELECT 1 FROM loan_links l WHERE l.transaction_id = t.id AND l.part_uuid = '' AND l.source = 'manual')
               FROM transactions t WHERE t.id = ?1",
            crate::vault::PENDING_SQL
        ),
        [transaction_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if pending {
        return Err(CoreError::invalid(tr(
            "Vorgemerkte Buchungen lassen sich erst aufteilen, wenn die Bank sie gebucht hat.",
        )));
    }
    if loan {
        return Err(CoreError::invalid(tr(
            "Die Buchung ist einem Darlehen zugeordnet. Heben Sie die Zuordnung auf, bevor Sie sie aufteilen.",
        )));
    }
    Ok(())
}

/// A booking has either its own category or a split, and a split booking no whole-booking loan
/// link (#1662; individual parts may link to loans, #2345). Repairs what device merges, imports
/// and older versions left (called after those, not after every rules run: a fetch creates
/// neither parts nor categories on split bookings, and the sweep reads every split booking,
/// ~90 ms on 3,800 of them): a split booking loses its own category, a whole-booking link a rule
/// made is dropped (rules skip split bookings, and link it again once the split is gone), one
/// made by hand becomes an exclusion, and orphaned part-level links are dropped. The parts decide.
/// No clock: every device derives the same after a merge. The cleared category is stamped
/// past both its old stamp and the split's (a tie would let "has a category" win the merge),
/// so an older copy of it from another device can't come back once the split is removed. The
/// WHERE clause makes that happen once per booking.
pub(crate) fn enforce_split_rules(conn: &rusqlite::Connection) -> Result<(), CoreError> {
    enforce_split_rules_on(conn, "(SELECT transaction_id FROM transaction_splits)")?;
    sweep_orphan_part_loan_links(conn, None)
}

/// `enforce_split_rules` for one booking, after a write that could break the rules for it only.
pub(crate) fn enforce_split_rules_for(
    conn: &rusqlite::Connection,
    transaction_id: i64,
) -> Result<(), CoreError> {
    enforce_split_rules_on(
        conn,
        &format!(
            "(SELECT transaction_id FROM transaction_splits WHERE transaction_id = {transaction_id})"
        ),
    )?;
    sweep_orphan_part_loan_links(conn, Some(transaction_id))
}

/// Drops part-level loan links whose split part no longer exists (#2345).
fn sweep_orphan_part_loan_links(
    conn: &rusqlite::Connection,
    transaction_id: Option<i64>,
) -> Result<(), CoreError> {
    if !crate::schema::has_table(conn, "main", "loan_links")? {
        return Ok(());
    }
    let live_dropped = match transaction_id {
        Some(id) => {
            let live = conn.execute(
                "DELETE FROM loan_links
                  WHERE transaction_id = ?1 AND part_uuid != '' AND source != 'excluded'
                    AND NOT EXISTS (SELECT 1 FROM transaction_splits sp
                                     WHERE sp.transaction_id = loan_links.transaction_id
                                       AND sp.uuid = loan_links.part_uuid)",
                [id],
            )?;
            conn.execute(
                "DELETE FROM loan_links
                  WHERE transaction_id = ?1 AND part_uuid != '' AND source = 'excluded'
                    AND NOT EXISTS (SELECT 1 FROM transaction_splits sp
                                     WHERE sp.transaction_id = loan_links.transaction_id
                                       AND sp.uuid = loan_links.part_uuid)",
                [id],
            )?;
            live
        }
        None => {
            let live = conn.execute(
                "DELETE FROM loan_links
                  WHERE part_uuid != '' AND source != 'excluded'
                    AND NOT EXISTS (SELECT 1 FROM transaction_splits sp
                                     WHERE sp.transaction_id = loan_links.transaction_id
                                       AND sp.uuid = loan_links.part_uuid)",
                [],
            )?;
            conn.execute(
                "DELETE FROM loan_links
                  WHERE part_uuid != '' AND source = 'excluded'
                    AND NOT EXISTS (SELECT 1 FROM transaction_splits sp
                                     WHERE sp.transaction_id = loan_links.transaction_id
                                       AND sp.uuid = loan_links.part_uuid)",
                [],
            )?;
            live
        }
    };
    if live_dropped > 0 {
        crate::loans::refresh_all(conn)?;
    }
    Ok(())
}

/// `enforce_split_rules` for the bookings `split` selects (SQL that yields booking ids).
pub(crate) fn enforce_split_rules_on(
    conn: &rusqlite::Connection,
    split: &str,
) -> Result<(), CoreError> {
    conn.execute(
        &format!(
            "UPDATE transactions SET category_id = NULL, rule_id = NULL, category_source = 'none',
                    category_ms = MAX(category_ms + 1, splits_ms)
              WHERE category_id IS NOT NULL AND id IN {split}"
        ),
        [],
    )?;
    // vaults from before the loan feature (schema 9 adds the table)
    if !crate::schema::has_table(conn, "main", "loan_links")? {
        return Ok(());
    }
    let dropped = conn.execute(
        &format!(
            "DELETE FROM loan_links WHERE part_uuid = '' AND source = 'rule' AND transaction_id IN {split}"
        ),
        [],
    )?;
    let excluded = conn.execute(
        &format!(
            "UPDATE loan_links
                SET source = 'excluded',
                    updated_ms = MAX(updated_ms + 1, (SELECT splits_ms FROM transactions WHERE id = loan_links.transaction_id))
              WHERE part_uuid = '' AND source = 'manual' AND transaction_id IN {split}"
        ),
        [],
    )?;
    if dropped + excluded > 0 {
        crate::loans::refresh_all(conn)?;
    }
    Ok(())
}

/// A part or a booking never gets a deleted category: its row stays, so the foreign key alone
/// lets it pass (CodeRabbit #1855).
fn ensure_live_category(conn: &rusqlite::Connection, category: i64) -> Result<(), CoreError> {
    let live: bool = conn
        .prepare_cached(
            "SELECT EXISTS(SELECT 1 FROM categories WHERE id = ?1 AND deleted_ms IS NULL)",
        )?
        .query_row([category], |r| r.get(0))?;
    if live {
        Ok(())
    } else {
        Err(CoreError::NotFound {
            what: trf("Kategorie {0}", &[&category]),
        })
    }
}

/// A booking turned into a split booking by an import keeps no category of its
/// own (its splits carry them, #654), unless the user set it.
pub(crate) fn clear_split_category(conn: &rusqlite::Connection, id: i64) -> Result<(), CoreError> {
    conn.prepare_cached(
        "UPDATE transactions SET category_id = NULL, category_source = 'none', rule_id = NULL, category_ms = ?2
          WHERE id = ?1 AND category_id IS NOT NULL AND category_source != 'manual'",
    )?
    .execute(params![id, crate::dates::now_ms()])?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn draft(booking_cents: i64, texts: &[&str]) -> SplitDraft {
        calculate_split_draft(
            booking_cents,
            &texts.iter().map(|text| (*text).into()).collect::<Vec<_>>(),
        )
    }

    #[test]
    fn split_draft_reports_input_problems_and_keeps_the_odd_cent() {
        let blank = draft(8_743, &[" "]);
        assert_eq!(blank.rest_cents, Some(8_743));
        assert_eq!(blank.problem, None);
        assert_eq!(blank.amounts_to_save, None);
        assert_eq!(
            draft(8_743, &["half"]).problem,
            Some(SplitDraftProblem::Unreadable)
        );
        assert_eq!(
            draft(8_743, &["50%", ""]).problem,
            Some(SplitDraftProblem::ZeroPart)
        );
        assert_eq!(
            draft(8_743, &["87,43"]).problem,
            Some(SplitDraftProblem::ZeroPart)
        );
        assert_eq!(
            draft(8_743, &["43,71"]).amounts_to_save,
            Some(vec![4_372, 4_371])
        );
        assert_eq!(
            draft(-8_743, &["50%"]).amounts_to_save,
            Some(vec![-4_372, -4_371])
        );

        let counter = draft(-5_900, &["200"]);
        assert!(counter.rest_is_negative);
        assert_eq!(counter.rest_cents, Some(14_100));
        assert_eq!(counter.amounts_to_save, Some(vec![14_100, -20_000]));
    }

    #[test]
    fn split_draft_checks_the_vaults_signed_addition_order() {
        let overflowing = draft(1, &["92233720368547758,07", "-92233720368547758,08"]);
        assert_eq!(overflowing.rest_cents, Some(2));
        assert_eq!(overflowing.problem, Some(SplitDraftProblem::OutOfRange));
        assert_eq!(overflowing.amounts_to_save, None);
        assert_eq!(
            draft(1, &["92233720368547758", "92233720368547758"]).problem,
            Some(SplitDraftProblem::OutOfRange)
        );

        // The vault accepts this signed order even though subtracting the sum of the
        // later parts in i64 would overflow.
        let (v, dir) = vault();
        let id = tx(&v, "extreme-split", "2026-01-01", i64::MIN, None);
        for text in ["100%", "92233720368547758,08"] {
            let draft = draft(i64::MIN, &[text, "0,01"]);
            let amounts = draft.amounts_to_save.unwrap();
            assert_eq!(amounts, vec![1, i64::MIN, -1]);
            v.set_transaction_splits(
                id,
                amounts
                    .into_iter()
                    .map(|amount_cents| TransactionSplitInput {
                        uuid: None,
                        category_id: None,
                        amount_cents,
                        note: String::new(),
                    })
                    .collect(),
            )
            .unwrap();
        }
        let (amount, parts) = v.split_editor_data(id).unwrap();
        assert_eq!(amount, i64::MIN);
        assert!(split_amounts_match(
            amount,
            parts.iter().map(|part| part.amount_cents)
        ));
        drop(v);
        let _ = std::fs::remove_dir_all(dir);
    }

    fn vault() -> (std::sync::Arc<Vault>, std::path::PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "gc-plan-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let v = Vault::open(dir.join("v.db").to_string_lossy().into(), vec![3u8; 32]).unwrap();
        {
            let c = v.db().unwrap();
            c.execute("INSERT INTO account_groups(name) VALUES ('G')", [])
                .unwrap();
            c.execute(
                "INSERT INTO accounts(group_id, external_ref, name) VALUES ((SELECT id FROM account_groups), 'A', 'K')",
                [],
            )
            .unwrap();
        }
        (v, dir)
    }

    fn cat(v: &Vault, name: &str, parent: Option<i64>) -> i64 {
        v.create_category(name.into(), parent, "tag".into(), "#000000".into())
            .unwrap()
    }

    fn tx(v: &Vault, ext: &str, date: &str, cents: i64, category: Option<i64>) -> i64 {
        let c = v.db().unwrap();
        c.execute(
            "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, category_id)
             VALUES ((SELECT id FROM accounts LIMIT 1), ?1, ?2, ?3, ?4)",
            params![ext, date, cents, category],
        )
        .unwrap();
        c.last_insert_rowid()
    }

    #[test]
    fn editing_splits_retains_uuids_rows_and_winner_order() {
        let (v, dir) = vault();
        let id = tx(&v, "identity", "2025-01-01", -100, None);
        let input = |uuid, amount| TransactionSplitInput {
            uuid,
            category_id: None,
            amount_cents: amount,
            note: " note ".into(),
        };
        assert!(v.list_transaction_splits(id).unwrap().is_empty());
        v.set_transaction_splits(id, vec![input(None, -40), input(None, -60)])
            .unwrap();
        let before = v.list_transaction_splits(id).unwrap();
        v.set_transaction_splits(
            id,
            vec![
                input(Some(before[1].uuid.clone()), -50),
                input(Some(before[0].uuid.clone()), -30),
                input(None, -20),
            ],
        )
        .unwrap();
        let after = v.list_transaction_splits(id).unwrap();
        assert_eq!(
            (after[0].id, &after[0].uuid),
            (before[1].id, &before[1].uuid)
        );
        assert_eq!(
            (after[1].id, &after[1].uuid),
            (before[0].id, &before[0].uuid)
        );
        assert!(after.iter().all(|p| p.note == "note"));
        assert!(before.iter().all(|p| p.uuid != after[2].uuid));
        let bad = vec![
            input(Some(before[0].uuid.clone()), -40),
            input(Some(before[0].uuid.clone()), -60),
        ];
        assert!(v.set_transaction_splits(id, bad).is_err());
        assert!(
            v.set_transaction_splits(
                id,
                vec![input(Some("missing".into()), -40), input(None, -60)]
            )
            .is_err()
        );
        assert_eq!(
            v.list_transaction_splits(id)
                .unwrap()
                .iter()
                .map(|p| &p.uuid)
                .collect::<Vec<_>>(),
            after.iter().map(|p| &p.uuid).collect::<Vec<_>>()
        );
        v.set_transaction_splits(
            id,
            vec![
                input(Some(after[2].uuid.clone()), -70),
                input(Some(after[0].uuid.clone()), -30),
            ],
        )
        .unwrap();
        assert_eq!(v.list_transaction_splits(id).unwrap().len(), 2);
        assert_eq!(
            v.db()
                .unwrap()
                .query_row(
                    "SELECT COUNT(*) FROM transaction_splits WHERE uuid=?1",
                    [&before[0].uuid],
                    |r| r.get::<_, i64>(0)
                )
                .unwrap(),
            0
        );
        v.set_transaction_splits(id, vec![]).unwrap();
        assert!(v.list_transaction_splits(id).unwrap().is_empty());
        drop(v);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// CodeRabbit (#1853): an import's parts get content-derived UUIDs, the same each time
    /// the same parts are imported for the same booking.
    #[test]
    fn imported_parts_get_content_derived_uuids() {
        let (v, dir) = vault();
        let id = tx(&v, "import", "2025-01-01", -100, None);
        let part = |amount, note: &str| TransactionSplitInput {
            uuid: None,
            category_id: None,
            amount_cents: amount,
            note: note.into(),
        };
        let lines = vec![part(-40, "a"), part(-40, "a"), part(-20, "b")];
        let import = || {
            let db = v.db().unwrap();
            store_splits(&db, id, &lines).unwrap();
            derive_split_uuids(&db, id).unwrap();
            drop(db);
            v.list_transaction_splits(id)
                .unwrap()
                .into_iter()
                .map(|p| (p.amount_cents, p.uuid))
                .collect::<Vec<_>>()
        };
        let first = import();
        v.db()
            .unwrap()
            .execute("DELETE FROM transaction_splits", [])
            .unwrap();
        assert_eq!(import(), first);
        assert!(
            first
                .iter()
                .all(|(_, u)| uuid::Uuid::parse_str(u).unwrap().get_version_num() == 5)
        );
        // the recipe of the schema 39 backfill: migrated and freshly imported parts agree
        {
            let db = v.db().unwrap();
            let identity = split_ids::booking_identity(&db, id).unwrap();
            assert_eq!(
                first[2].1,
                split_ids::part_uuid(&identity, &None, -20, "b", 0)
            );
            assert_eq!(
                first[1].1,
                split_ids::part_uuid(&identity, &None, -40, "a", 1)
            );
        }
        // a part a refund link names keeps its UUID when a reimport would derive another one
        let linked = first[2].1.clone();
        let refund = tx(&v, "refund", "2025-01-05", 20, None);
        let changed = vec![part(-40, "a"), part(-40, "a"), part(-20, "b neu")];
        let keep: Vec<_> = v
            .list_transaction_splits(id)
            .unwrap()
            .into_iter()
            .zip(changed)
            .map(|(old, mut new)| {
                new.uuid = Some(old.uuid);
                new
            })
            .collect();
        {
            let db = v.db().unwrap();
            db.execute(
                "INSERT INTO refund_links(refund_id, refund_part, original_id, original_part,
                     refund_cents, original_cents, created_ms, changed_ms)
                 VALUES (?1, '', ?2, ?3, 20, 20, 1, 1)",
                params![refund, id, linked],
            )
            .unwrap();
            store_splits(&db, id, &keep).unwrap();
            derive_split_uuids(&db, id).unwrap();
        }
        assert_eq!(v.list_transaction_splits(id).unwrap()[2].uuid, linked);
        drop(v);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// ADR 0004: A (−40, linked) and B (−40, unlinked) become one new −40 part, C goes from −20
    /// to −60. Two removed parts of that amount: no inheritance, A's link goes inactive.
    #[test]
    fn unreferenced_removed_parts_still_make_uuid_inheritance_ambiguous() {
        let (v, dir) = vault();
        let id = tx(&v, "inherit", "2025-01-01", -100, None);
        let part = |uuid, amount| TransactionSplitInput {
            uuid,
            category_id: None,
            amount_cents: amount,
            note: String::new(),
        };
        v.set_transaction_splits(id, vec![part(None, -40), part(None, -40), part(None, -20)])
            .unwrap();
        let parts = v.list_transaction_splits(id).unwrap();
        let refund = tx(&v, "inherit-refund", "2025-01-05", 40, None);
        v.db()
            .unwrap()
            .execute(
                "INSERT INTO refund_links(refund_id, refund_part, original_id, original_part,
                     refund_cents, original_cents, created_ms, changed_ms)
                 VALUES (?1, '', ?2, ?3, 40, 40, 1, 1)",
                params![refund, id, parts[0].uuid],
            )
            .unwrap();
        v.set_transaction_splits(
            id,
            vec![part(None, -40), part(Some(parts[2].uuid.clone()), -60)],
        )
        .unwrap();
        let after = v.list_transaction_splits(id).unwrap();
        assert_eq!(after.len(), 2);
        assert!(
            after
                .iter()
                .all(|p| p.uuid != parts[0].uuid && p.uuid != parts[1].uuid)
        );
        drop(v);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// CodeRabbit (#1855): a part never names a soft-deleted category.
    #[test]
    fn parts_never_name_a_deleted_category() {
        let (v, dir) = vault();
        let gone = cat(&v, "Test-Weg", None);
        let id = tx(&v, "deleted-cat", "2025-01-01", -100, None);
        v.db()
            .unwrap()
            .execute("UPDATE categories SET deleted_ms = 1 WHERE id = ?1", [gone])
            .unwrap();
        let part = |category, amount| TransactionSplitInput {
            uuid: None,
            category_id: category,
            amount_cents: amount,
            note: String::new(),
        };
        assert!(
            v.set_transaction_splits(id, vec![part(Some(gone), -40), part(None, -60)])
                .is_err()
        );
        assert!(v.list_transaction_splits(id).unwrap().is_empty());
        v.set_transaction_splits(id, vec![part(None, -40), part(None, -60)])
            .unwrap();
        drop(v);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn budget_progress_includes_subcategories_and_month_only() {
        let (v, dir) = vault();
        let food = cat(&v, "Test-Essen", None);
        let sub = cat(&v, "Test-Bäcker", Some(food));
        v.set_category_budget(food, Some(10_000)).unwrap();
        tx(&v, "1", "2025-03-05", -4_000, Some(food));
        tx(&v, "2", "2025-03-20", -5_000, Some(sub));
        tx(&v, "3", "2025-03-21", 1_000, Some(food)); // refund
        tx(&v, "4", "2025-04-01", -9_999, Some(food)); // other month
        let p = v.list_category_budget_progress(2025, 3).unwrap();
        assert_eq!(p.len(), 1);
        assert_eq!(p[0].spent_cents, 8_000);
        assert_eq!(p[0].remaining_cents, 2_000);
        assert!((p[0].percent - 80.0).abs() < 1e-9);
        v.set_category_budget(food, None).unwrap();
        assert!(v.list_category_budget_progress(2025, 3).unwrap().is_empty());
        assert!(v.set_category_budget(food, Some(0)).is_err());
        assert!(v.list_category_budget_progress(2025, 13).is_err());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn category_history_sums_per_month_with_subcategories() {
        let (v, dir) = vault();
        let ins = cat(&v, "Test-Versicherung", None);
        let sub = cat(&v, "Test-BU", Some(ins));
        let other = cat(&v, "Test-Anderes", None);
        tx(&v, "1", "2025-01-05", -1_000, Some(ins));
        tx(&v, "2", "2025-01-20", -500, Some(sub));
        tx(&v, "3", "2025-03-01", -2_000, Some(sub));
        tx(&v, "4", "2025-03-02", -9_999, Some(other));
        let h = v
            .category_history(ins, vec![], None, Some("2025-03-31".into()))
            .unwrap();
        let got: Vec<(&str, i64)> = h.iter().map(|p| (p.period.as_str(), p.cents)).collect();
        // months without bookings between the first and last one count as 0 (#2320)
        assert_eq!(
            got,
            vec![("2025-01", -1_500), ("2025-02", 0), ("2025-03", -2_000)]
        );
        let h = v
            .category_history(
                ins,
                vec![],
                Some("2025-02-01".into()),
                Some("2025-03-31".into()),
            )
            .unwrap();
        let got: Vec<(&str, i64)> = h.iter().map(|p| (p.period.as_str(), p.cents)).collect();
        assert_eq!(got, vec![("2025-02", 0), ("2025-03", -2_000)]);
        assert!(
            v.category_history(ins, vec![-1], None, None)
                .unwrap()
                .is_empty()
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn category_history_without_an_end_fills_empty_periods_up_to_today() {
        let (v, dir) = vault();
        let ins = cat(&v, "Test-Versicherung", None);
        tx(&v, "1", "2022-04-05", -1_000, Some(ins));
        let today = crate::dates::today_iso();
        // "Alle" has no `date_to`: trailing years and months without bookings still count as 0 (#2434)
        let years = v
            .category_history_by_unit(ins, vec![], None, None, 4)
            .unwrap();
        let this_year: i32 = today[..4].parse().unwrap();
        assert_eq!(years.len(), (this_year - 2022 + 1) as usize);
        assert_eq!((years[0].period.as_str(), years[0].cents), ("2022", -1_000));
        assert_eq!(years.last().unwrap().period, today[..4]);
        assert!(years[1..].iter().all(|p| p.cents == 0));
        let months = v.category_history(ins, vec![], None, None).unwrap();
        assert_eq!(months[0].period, "2022-04");
        assert_eq!(months.last().unwrap().period, today[..7]);
        assert!(months[1..].iter().all(|p| p.cents == 0));
        // a booking after today extends the range to its period
        tx(&v, "2", "2099-02-01", 500, Some(ins));
        let years = v
            .category_history_by_unit(ins, vec![], None, None, 4)
            .unwrap();
        assert_eq!(
            years.last().map(|p| (p.period.as_str(), p.cents)),
            Some(("2099", 500))
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn category_history_by_unit_fills_empty_periods_up_to_the_range_end() {
        let (v, dir) = vault();
        let ins = cat(&v, "Test-Versicherung", None);
        tx(&v, "1", "2022-04-05", -1_000, Some(ins));
        tx(&v, "2", "2024-06-20", 300, Some(ins));
        let got = |from: &str, to: &str, unit: u32| -> Vec<(String, i64)> {
            v.category_history_by_unit(ins, vec![], Some(from.into()), Some(to.into()), unit)
                .unwrap()
                .into_iter()
                .map(|p| (p.period, p.cents))
                .collect()
        };
        // years: empty ones before, between and after the bookings up to `date_to` count as 0,
        // sums keep their sign (#2320)
        assert_eq!(
            got("2021-01-01", "2026-12-31", 4),
            [
                ("2021", 0),
                ("2022", -1_000),
                ("2023", 0),
                ("2024", 300),
                ("2025", 0),
                ("2026", 0)
            ]
            .map(|(p, c)| (p.to_string(), c))
        );
        // months: trailing empty months up to `date_to` count as 0 too
        assert_eq!(
            got("2024-05-01", "2024-08-31", 7),
            [
                ("2024-05", 0),
                ("2024-06", 300),
                ("2024-07", 0),
                ("2024-08", 0)
            ]
            .map(|(p, c)| (p.to_string(), c))
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn splits_validate_and_drive_category_totals() {
        let (v, dir) = vault();
        let a = cat(&v, "Test-A", None);
        let b = cat(&v, "Test-B", None);
        v.set_category_budget(b, Some(5_000)).unwrap();
        let id = tx(&v, "1", "2025-05-02", -3_000, Some(a));
        let inp = |c, amount| TransactionSplitInput {
            uuid: None,
            category_id: Some(c),
            amount_cents: amount,
            note: String::new(),
        };
        // wrong sum / single part rejected
        assert!(
            v.set_transaction_splits(id, vec![inp(a, -1_000), inp(b, -1_000)])
                .is_err()
        );
        assert!(v.set_transaction_splits(id, vec![inp(a, -3_000)]).is_err());
        v.set_transaction_splits(id, vec![inp(a, -1_000), inp(b, -2_000)])
            .unwrap();
        assert_eq!(v.list_transaction_splits(id).unwrap().len(), 2);
        let p = v.list_category_budget_progress(2025, 5).unwrap();
        assert_eq!(p[0].spent_cents, 2_000);
        let cats = v.list_categories(None, None).unwrap();
        let own = |cid| cats.iter().find(|c| c.id == cid).unwrap().own_total_cents;
        assert_eq!((own(a), own(b)), (-1_000, -2_000));
        // splitting took the booking's own category (#1662): clearing the split leaves none,
        // and the category comes back only when it is set again, in one step
        v.set_transaction_splits(id, vec![]).unwrap();
        let own_a = |v: &Vault| {
            v.list_categories(None, None)
                .unwrap()
                .iter()
                .find(|c| c.id == a)
                .unwrap()
                .own_total_cents
        };
        assert_eq!(own_a(&v), 0);
        v.set_transaction_splits(id, vec![inp(a, -1_000), inp(b, -2_000)])
            .unwrap();
        v.replace_split_with_category(id, Some(a)).unwrap();
        assert!(v.list_transaction_splits(id).unwrap().is_empty());
        assert_eq!(own_a(&v), -3_000);
        assert!(v.set_transaction_splits(9_999, vec![]).is_err());
        let _ = std::fs::remove_dir_all(dir);
    }

    /// #427: +59 EUR split into +200 EUR and a counter part of -141 EUR (signed sum = booking).
    #[test]
    fn splits_allow_mixed_signs_when_the_signed_sum_matches() {
        let (v, dir) = vault();
        let a = cat(&v, "Test-A", None);
        let b = cat(&v, "Test-B", None);
        let id = tx(&v, "1", "2025-05-02", 5_900, Some(a));
        let inp = |c, amount| TransactionSplitInput {
            uuid: None,
            category_id: Some(c),
            amount_cents: amount,
            note: String::new(),
        };
        v.set_transaction_splits(id, vec![inp(a, 20_000), inp(b, -14_100)])
            .unwrap();
        let parts = v.list_transaction_splits(id).unwrap();
        assert_eq!(parts.iter().map(|p| p.amount_cents).sum::<i64>(), 5_900);
        assert!(parts.iter().any(|p| p.amount_cents == -14_100));
        // signed sum off, or a zero part: still rejected
        assert!(
            v.set_transaction_splits(id, vec![inp(a, 20_000), inp(b, -14_000)])
                .is_err()
        );
        assert!(
            v.set_transaction_splits(id, vec![inp(a, 5_900), inp(b, 0)])
                .is_err()
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn templates_roundtrip() {
        let (v, dir) = vault();
        let mut t = TransferTemplate {
            id: 0,
            name: "Miete".into(),
            recipient_name: "Vermieter".into(),
            recipient_iban: "de89 3704 0044 0532 0130 00".into(),
            recipient_bic: String::new(),
            default_amount_cents: Some(80_000),
            default_purpose: "Miete".into(),
        };
        let id = v.save_transfer_template(t.clone()).unwrap();
        let l = v.list_transfer_templates().unwrap();
        assert_eq!(l.len(), 1);
        assert_eq!(l[0].recipient_iban, "DE89370400440532013000");
        t.id = id;
        t.default_amount_cents = Some(85_000);
        v.save_transfer_template(t.clone()).unwrap();
        assert_eq!(
            v.list_transfer_templates().unwrap()[0].default_amount_cents,
            Some(85_000)
        );
        t.default_amount_cents = Some(0);
        assert!(v.save_transfer_template(t).is_err());
        v.delete_transfer_template(id).unwrap();
        assert!(v.list_transfer_templates().unwrap().is_empty());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cashflow_drilldown_handles_mixed_split_roles() {
        use crate::models::CategoryRole;

        let (v, dir) = vault();

        let income_cat = cat(&v, "Test-Income", None);
        let expense_cat = cat(&v, "Test-Expense", None);
        let transfer_cat = cat(&v, "Test-Transfer", None);

        v.set_category_role(income_cat, Some(CategoryRole::Income))
            .unwrap();
        v.set_category_role(expense_cat, Some(CategoryRole::Consumption))
            .unwrap();
        v.set_category_role(transfer_cat, Some(CategoryRole::Neutral))
            .unwrap();

        let id = tx(&v, "mixed-split", "2025-02-10", 5_000, None);

        let part = |category, amount| TransactionSplitInput {
            uuid: None,
            category_id: Some(category),
            amount_cents: amount,
            note: String::new(),
        };

        v.set_transaction_splits(
            id,
            vec![
                part(income_cat, 20_000),
                part(expense_cat, -8_000),
                part(expense_cat, -2_000),
                part(transfer_cat, -5_000),
            ],
        )
        .unwrap();

        for (granularity, key, month) in [
            (PeriodGranularity::Month, "2025-02", 2),
            (PeriodGranularity::Quarter, "2025-Q1", 3),
            (PeriodGranularity::Year, "2025", 3),
        ] {
            let income = v
                .cashflow_bookings(granularity, key.into(), true, None, false)
                .unwrap();
            let expenses = v
                .cashflow_bookings(granularity, key.into(), false, None, false)
                .unwrap();

            assert_eq!(income.len(), 1);
            assert_eq!(expenses.len(), 1);

            assert_eq!(income[0].booking.id, id);
            assert_eq!(expenses[0].booking.id, id);

            assert_eq!(income[0].contribution_cents, 20_000);
            assert_eq!(expenses[0].contribution_cents, 10_000);

            let bars = cashflow_for(&v, granularity, 1, &[], 2025, month, false).unwrap();

            assert_eq!(bars[0].key, key);
            assert_eq!(bars[0].income_cents, income[0].contribution_cents);
            assert_eq!(bars[0].expense_cents, expenses[0].contribution_cents);
        }

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn cashflow_drilldown_reconciles_with_month_quarter_and_year() {
        let (v, dir) = vault();
        let income_id = tx(&v, "income", "2025-02-05", 50_000, None);
        let spending_id = tx(&v, "spend", "2025-02-10", -20_000, None);
        let small_id = tx(&v, "small", "2025-02-20", -4_000, None);
        let march_id = tx(&v, "march", "2025-03-01", -7_000, None);

        for (granularity, key) in [
            (PeriodGranularity::Month, "2025-02"),
            (PeriodGranularity::Quarter, "2025-Q1"),
            (PeriodGranularity::Year, "2025"),
        ] {
            let income = v
                .cashflow_bookings(granularity, key.into(), true, None, false)
                .unwrap();
            let expenses = v
                .cashflow_bookings(granularity, key.into(), false, None, false)
                .unwrap();
            let expected = cashflow_for(
                &v,
                granularity,
                1,
                &[],
                2025,
                if granularity == PeriodGranularity::Month {
                    2
                } else {
                    3
                },
                false,
            )
            .unwrap();
            let bar = &expected[0];
            assert_eq!(bar.key, key);
            assert_eq!(
                income.iter().map(|r| r.contribution_cents).sum::<i64>(),
                bar.income_cents
            );
            assert_eq!(
                expenses.iter().map(|r| r.contribution_cents).sum::<i64>(),
                bar.expense_cents
            );
            assert_eq!(income[0].booking.id, income_id);
            assert_eq!(expenses[0].booking.id, spending_id);
            assert_eq!(
                expenses[1].booking.id,
                if granularity == PeriodGranularity::Month {
                    small_id
                } else {
                    march_id
                }
            );
        }
        assert!(
            v.cashflow_bookings(
                PeriodGranularity::Month,
                "2025-13".into(),
                false,
                None,
                false
            )
            .is_err()
        );
        assert!(
            v.cashflow_bookings(
                PeriodGranularity::Quarter,
                "2025-Q5".into(),
                false,
                None,
                false
            )
            .is_err()
        );
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn cashflow_periods() {
        let (v, dir) = vault();
        tx(&v, "1", "2025-01-10", 100_000, None);
        tx(&v, "2", "2025-02-10", -30_000, None);
        tx(&v, "3", "2025-05-10", -10_000, None);
        tx(&v, "4", "2024-12-31", -5_000, None);
        let m = cashflow_for(&v, PeriodGranularity::Month, 3, &[], 2025, 2, false).unwrap();
        assert_eq!(
            m.iter().map(|p| p.key.as_str()).collect::<Vec<_>>(),
            ["2024-12", "2025-01", "2025-02"]
        );
        assert_eq!((m[1].income_cents, m[2].expense_cents), (100_000, 30_000));
        let q = cashflow_for(&v, PeriodGranularity::Quarter, 2, &[], 2025, 5, false).unwrap();
        assert_eq!(q[0].key, "2025-Q1");
        assert_eq!(
            (q[0].income_cents, q[0].expense_cents, q[1].expense_cents),
            (100_000, 30_000, 10_000)
        );
        let y = cashflow_for(&v, PeriodGranularity::Year, 2, &[], 2025, 5, false).unwrap();
        assert_eq!(
            (y[0].key.as_str(), y[0].expense_cents, y[1].expense_cents),
            ("2024", 5_000, 40_000)
        );
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn category_filter_matches_split_parts_and_csv_export() {
        let (v, dir) = vault();
        let food = cat(&v, "Test-Essen2", None);
        let fun = cat(&v, "Test-Spass2", None);
        let id = tx(&v, "s1", "2025-03-05", -3_000, Some(food));
        v.set_transaction_splits(
            id,
            vec![
                TransactionSplitInput {
                    uuid: None,
                    category_id: Some(food),
                    amount_cents: -1_000,
                    note: String::new(),
                },
                TransactionSplitInput {
                    uuid: None,
                    category_id: Some(fun),
                    amount_cents: -2_000,
                    note: String::new(),
                },
            ],
        )
        .unwrap();
        let f = BookingFilter {
            category_id: Some(fun),
            limit: 50,
            ..Default::default()
        };
        let page = v.list_transactions(f.clone()).unwrap();
        assert_eq!(page.total_count, 1);
        // only the split part of the filtered category counts in the KPIs
        assert_eq!(page.expense_cents, -2_000);
        assert_eq!(page.flow.consumption_cents, 2_000);
        let food_page = v
            .list_transactions(BookingFilter {
                category_id: Some(food),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(food_page.expense_cents, -1_000);
        // fully split: not "ohne Kategorie", even though the booking's own category is set
        let unc = v
            .list_transactions(BookingFilter {
                uncategorized_only: true,
                ..Default::default()
            })
            .unwrap();
        assert!(unc.transactions.iter().all(|t| t.id != id));
        // overflowing parts are rejected instead of wrapping to the booking amount
        assert!(
            v.set_transaction_splits(
                id,
                vec![
                    TransactionSplitInput {
                        uuid: None,
                        category_id: Some(food),
                        amount_cents: i64::MAX,
                        note: String::new(),
                    },
                    TransactionSplitInput {
                        uuid: None,
                        category_id: Some(fun),
                        amount_cents: i64::MAX,
                        note: String::new(),
                    },
                ],
            )
            .is_err()
        );
        let csv = v.export_bookings_csv(f).unwrap();
        assert!(csv.starts_with(
            "\u{FEFF}Datum;Konto;Name;IBAN;Verwendungszweck;Kategorie;Tags;Betrag;Währung\r\n"
        ));
        assert_eq!(csv.lines().count(), 2);
        assert!(csv.ends_with(";Test-Spass2;;-20,00;EUR\r\n"));
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn cashflow_ignores_transfers_between_own_accounts() {
        let (v, dir) = vault();
        let today = crate::dates::today();
        let date = crate::dates::iso(today);
        {
            let c = v.db().unwrap();
            c.execute(
                "UPDATE accounts SET iban = 'DE02 1203 0000 0000 2020 51'",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty_iban)
                 VALUES ((SELECT id FROM accounts LIMIT 1), 'own', ?1, -50000, 'de02120300000000202051')",
                [&date],
            )
            .unwrap();
        }
        tx(&v, "real", &date, -1_000, None);
        let cf = cashflow_for(
            &v,
            PeriodGranularity::Month,
            1,
            &[],
            today.year().into(),
            today.month() as u32,
            false,
        )
        .unwrap();
        assert_eq!(cf.last().unwrap().expense_cents, 1_000);
        let details = v
            .cashflow_bookings(
                PeriodGranularity::Month,
                format!("{}-{:02}", today.year(), today.month()),
                false,
                None,
                false,
            )
            .unwrap();
        assert_eq!(
            details.len(),
            1,
            "own transfer must not appear in drilldown"
        );
        assert_eq!(details[0].contribution_cents, 1_000);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn cashflow_limited_to_selected_accounts() {
        let (v, dir) = vault();
        let other = {
            let c = v.db().unwrap();
            c.execute(
                "INSERT INTO accounts(group_id, external_ref, name) VALUES ((SELECT id FROM account_groups), 'B', 'L')",
                [],
            )
            .unwrap();
            let other = c.last_insert_rowid();
            c.execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents)
                 VALUES (?1, 'b1', '2025-02-10', -7000)",
                [other],
            )
            .unwrap();
            other
        };
        tx(&v, "a1", "2025-02-05", -3_000, None);
        let first: i64 = v
            .db()
            .unwrap()
            .query_row(
                "SELECT id FROM accounts WHERE external_ref = 'A'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let expense = |ids: &[i64]| {
            cashflow_for(&v, PeriodGranularity::Month, 1, ids, 2025, 2, false).unwrap()[0]
                .expense_cents
        };
        assert_eq!(expense(&[]), 10_000);
        assert_eq!(expense(&[first]), 3_000);
        assert_eq!(expense(&[other]), 7_000);
        assert_eq!(expense(&[first, other]), 10_000);
        std::fs::remove_dir_all(dir).ok();
    }
}
