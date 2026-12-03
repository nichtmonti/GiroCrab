//! Booking list (filter, paging, enrichment), booking edits and CSV export.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use rusqlite::{ToSql, params, params_from_iter};

use super::Vault;
use super::cache::DataStamp;
use crate::error::CoreError;
use crate::i18n::{tr, trf};
use crate::iban::normalize_iban;
use crate::merchants::{
    FlowKind, MerchantResolver, MerchantRules, classify_by_kind, clean_purpose, payment_method,
};
use crate::models::*;
use crate::money::parse_cents;

/// Booking between two own accounts. A transfer-named category always wins.
/// Both transfer heuristics — the counterparty-IBAN check and `classify()`'s
/// transfer wording in the booking text (MoneyMoney types internal transfers
/// "Umbuchung", comdirect "Übertrag / Überweisung") — only apply to bookings
/// the user has not categorised and that `classify()` did not already see as
/// investment / perk: an explicit category ("Sonstige Einnahmen" on a child's
/// account) or an ETF savings plan on a depot settlement account must keep its
/// flow (Issue #94).
fn is_own_transfer(t: &Booking, own_ibans: &HashSet<String>, transfer_category: bool) -> bool {
    if transfer_category {
        return true;
    }
    if t.category_id.is_some() || matches!(t.flow, FlowKind::Investment | FlowKind::Perk) {
        return false;
    }
    let iban = normalize_iban(&t.counterparty_iban);
    !iban.is_empty() && own_ibans.contains(&iban)
}

/// Compact search text that is an IBAN (CCdd…) or a digit-only account number.
fn is_account_number_query(compact: &str) -> bool {
    if compact.len() < 6 || !compact.chars().all(|c| c.is_ascii_alphanumeric()) {
        return false;
    }
    let b = compact.as_bytes();
    if b.len() >= 15
        && b[0].is_ascii_uppercase()
        && b[1].is_ascii_uppercase()
        && b[2].is_ascii_digit()
        && b[3].is_ascii_digit()
    {
        return true;
    }
    compact.chars().all(|c| c.is_ascii_digit())
}

/// WHERE clause "booking `t` belongs to the categories `cat_match`" (e.g. `= ?3`,
/// `IS NULL`), split-aware like `planning::effective_sql`: an unsplit booking by
/// its own category, a split booking only by the categories of its parts.
fn category_match_sql(cat_match: &str) -> String {
    format!(
        "((t.category_id {cat_match} AND NOT EXISTS (SELECT 1 FROM transaction_splits sp WHERE sp.transaction_id = t.id)) \
         OR EXISTS (SELECT 1 FROM transaction_splits sp WHERE sp.transaction_id = t.id AND sp.category_id {cat_match}))"
    )
}

/// The specific MoneyMoney category used for security purchases. Match complete
/// category components to avoid reclassifying unrelated purchases or savings.
fn is_imported_security_purchase_category(path: &str) -> bool {
    let parts: Vec<_> = path.split('›').map(|p| p.trim()).collect();
    parts.len() >= 2
        && parts.last().is_some_and(|p| {
            matches!(
                p.to_lowercase().as_str(),
                "wertpapieranlage" | "etf-sparpläne"
            )
        })
        && (parts[parts.len() - 2].eq_ignore_ascii_case("Sparen & Anlegen")
            || parts[parts.len() - 2].eq_ignore_ascii_case("Sparen & Investieren"))
}

/// Explicit custom category for security sale proceeds.
fn is_security_sale_category(path: &str) -> bool {
    path.rsplit('›')
        .next()
        .is_some_and(|p| p.trim().to_lowercase() == "wertpapierverkäufe")
}

/// Extract a security name from a broker purpose ending in a quantity and Stk.
fn security_display_name(purpose: &str) -> Option<&str> {
    let purpose = purpose.trim();
    let (prefix, unit) = purpose.rsplit_once(char::is_whitespace)?;
    if !unit.eq_ignore_ascii_case("Stk") && !unit.eq_ignore_ascii_case("Stk.") {
        return None;
    }
    let (name, quantity) = prefix.trim_end().rsplit_once(char::is_whitespace)?;
    let name = name.trim();
    if name.is_empty()
        || !name.chars().any(char::is_alphabetic)
        || !quantity.chars().any(|c| c.is_ascii_digit())
        || !quantity
            .chars()
            .all(|c| c.is_ascii_digit() || c == '.' || c == ',')
    {
        return None;
    }
    Some(name)
}

/// Curated issuer domains for security names, never guessed from arbitrary text.
fn security_issuer_logo(name: &str) -> Option<(&'static str, &'static str)> {
    let name = name.to_lowercase();
    [
        ("vanguard ", "de.vanguard", "#96151D"),
        ("wisdomtree ", "wisdomtree.eu", "#166534"),
        ("vaneck ", "vaneck.com", "#003B71"),
        ("ishares ", "ishares.com", "#1A1A1A"),
        ("boerse stuttgart ", "euwaxgold.de", "#005CA9"),
        ("börse stuttgart ", "euwaxgold.de", "#005CA9"),
        ("xtrackers ", "dws.com", "#0B7FAB"),
        ("amundi ", "amundi.de", "#0F2B5B"),
        ("spdr ", "ssga.com", "#003B71"),
    ]
    .into_iter()
    .find_map(|(prefix, domain, color)| name.starts_with(prefix).then_some((domain, color)))
}

/// Adds merchant, flow kind, payment method and clean purpose to a booking.
/// `rules`: the vault's merchant recognition (#1373); `paypal`: its account is a
/// PayPal account (see `BookingFinisher`).
pub(crate) fn enrich(
    t: &mut Booking,
    rules: &MerchantRules,
    paypal: bool,
    category_role: Option<CategoryRole>,
) {
    // flow and recurring series read the bundled merchant: the user's changes only rename
    let (merchant, bundled) = rules.resolve_with_bundled(&t.counterparty, &t.purpose);
    t.merchant = merchant;
    t.merchant_name = t.merchant.name.clone();
    t.merchant_domain = Some(t.merchant.domain.clone()).filter(|d| !d.is_empty());
    t.merchant_svg_path = Some(t.merchant.svg_path.clone()).filter(|d| !d.is_empty());
    t.merchant_hex_color = t.merchant.color_hex.clone();
    // Only the category role classifies (#931): a custom category named like a built-in
    // defaults to Consumption unless the user assigns it a role.
    t.flow = classify_by_kind(
        t.amount_cents,
        &t.counterparty,
        &t.purpose,
        &t.booking_text,
        bundled.kind,
        category_role,
        t.account_kind,
    );
    t.payment_method = payment_method(
        &t.booking_text,
        &t.purpose,
        t.account_kind,
        t.amount_cents,
        paypal,
    );
    t.clean_purpose = clean_purpose(&t.purpose);
    t.recurrence_key = crate::recurring::series_key_with(t, &bundled.key);
}

/// Tables behind a booking row; a deleted category or rule reads as none
/// (what the old SET NULL did).
const BOOKING_FROM_SQL: &str = "FROM transactions t JOIN accounts a ON a.id = t.account_id
     LEFT JOIN categories cat ON cat.id = t.category_id AND cat.deleted_ms IS NULL
     LEFT JOIN rules r ON r.id = t.rule_id AND r.deleted_ms IS NULL";

/// `BOOKING_FROM_SQL` reached from the split parts (`sp`, #1662): `CROSS JOIN` makes SQLite
/// start with the few parts instead of probing them for every booking (~100 ms on 47k
/// bookings with 3,800 split ones, against a few ms).
const SPLIT_PARTS_FROM_SQL: &str = "FROM transaction_splits sp
     CROSS JOIN transactions t ON t.id = sp.transaction_id
     JOIN accounts a ON a.id = t.account_id
     LEFT JOIN categories cat ON cat.id = t.category_id AND cat.deleted_ms IS NULL
     LEFT JOIN rules r ON r.id = t.rule_id AND r.deleted_ms IS NULL";

/// SELECT list read by `booking_from_row`; `share_sql` is the KPI share (column 21).
/// The document count (column 16) is stored files plus references (#590).
fn booking_columns(share_sql: &str) -> String {
    let links = crate::document_links::COUNT_FOR_BOOKING_SQL;
    format!(
        "t.id, t.account_id, a.name, t.booking_date, t.value_date, t.amount_cents, t.currency, t.counterparty,
         t.counterparty_iban, t.purpose, t.booking_text, cat.id, t.category_source, r.id, t.checked, a.kind,
         (SELECT count(*) FROM booking_documents d WHERE d.booking_id = t.id) + {links}, t.note,
         t.purpose_code, t.gvc, t.salary_flag, {share_sql},
         ((t.external_id LIKE 'pending-%' OR t.external_id LIKE 'advanzia-hold-%')), t.item_refs, t.end_to_end_id, t.mandate_id, t.creditor_id, t.external_id"
    )
}

/// (KPI share, raw booking) of one `booking_columns` row; `BookingFinisher` fills the rest.
fn booking_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<(i64, Booking)> {
    let cat: Option<i64> = r.get(11)?;
    let src: String = r.get(12)?;
    let share: i64 = r.get(21)?;
    Ok((
        share,
        Booking {
            id: r.get(0)?,
            account_id: r.get(1)?,
            account_name: r.get(2)?,
            booking_date: r.get(3)?,
            value_date: r.get(4)?,
            amount_cents: r.get(5)?,
            currency: r.get(6)?,
            counterparty: r.get(7)?,
            counterparty_iban: r.get(8)?,
            purpose: r.get(9)?,
            booking_text: r.get(10)?,
            category_id: cat,
            category_name: String::new(),
            category_path: String::new(),
            category_color_hex: String::new(),
            category_symbol: String::new(),
            category_source: match src.as_str() {
                "rule" => CategorySource::Rule,
                "manual" => CategorySource::Manual,
                _ => CategorySource::None,
            },
            rule_id: r.get(13)?,
            checked: r.get::<_, i64>(14)? != 0,
            merchant: MerchantResolver::placeholder(),
            merchant_name: String::new(),
            merchant_domain: None,
            merchant_svg_path: None,
            merchant_hex_color: String::new(),
            payment_method: String::new(),
            flow: FlowKind::Consumption,
            clean_purpose: String::new(),
            account_kind: AccountKind::from_str(&r.get::<_, String>(15)?),
            document_count: r.get::<_, i64>(16)? as u32,
            note: r.get(17)?,
            purpose_code: r.get(18)?,
            gvc: r.get(19)?,
            salary_flag: r.get::<_, Option<i64>>(20)?.map(|f| f != 0),
            is_salary: false,
            recurrence_key: String::new(),
            is_pending: r.get::<_, i64>(22)? != 0,
            item_refs: r.get(23)?,
            end_to_end_id: r.get(24)?,
            mandate_id: r.get(25)?,
            creditor_id: r.get(26)?,
            external_id: r.get(27)?,
            tags: Vec::new(),
            refund_marker: "none".into(),
            refund_cents: 0,
            refunded_cents: 0,
            split_count: 0,
            shown_cents: None,
            parts: Vec::new(),
        },
    ))
}

/// Fills the tags of `bookings` with one query per 500 rows (never per row).
pub(crate) fn attach_tags(
    db: &rusqlite::Connection,
    bookings: &mut [Booking],
) -> Result<(), CoreError> {
    if bookings.is_empty() {
        return Ok(());
    }
    let ids: Vec<i64> = bookings.iter().map(|b| b.id).collect();
    let mut tags = crate::tags::tags_for_bookings(db, &ids)?;
    for b in bookings {
        b.tags = tags.remove(&b.id).unwrap_or_default();
    }
    Ok(())
}

/// A split booking's parts (#1662), and since it has no category of its own (#654), its row
/// names the categories of its parts instead of reading "Ohne Kategorie". One query per 500
/// rows, only for split bookings.
pub(crate) fn attach_split_categories(
    db: &rusqlite::Connection,
    bookings: &mut [Booking],
) -> Result<(), CoreError> {
    attach_matching_split_parts(db, bookings, None)
}

fn attach_matching_split_parts(
    db: &rusqlite::Connection,
    bookings: &mut [Booking],
    matching: Option<&HashSet<String>>,
) -> Result<(), CoreError> {
    for chunk in bookings.chunks_mut(500) {
        let ids: Vec<String> = chunk
            .iter()
            .filter(|b| b.split_count > 0)
            .map(|b| b.id.to_string())
            .collect();
        if ids.is_empty() {
            continue;
        }
        let mut st = db.prepare(&format!(
            "SELECT sp.transaction_id, c.id, c.name, c.color_hex, c.sf_symbol, sp.amount_cents, sp.note, sp.uuid
               FROM transaction_splits sp
               LEFT JOIN categories c ON c.id = sp.category_id AND c.deleted_ms IS NULL
              WHERE sp.transaction_id IN ({}) ORDER BY sp.position, sp.id",
            ids.join(",")
        ))?;
        let mut parts: HashMap<i64, Vec<BookingPart>> = HashMap::new();
        let rows = st.query_map([], |r| {
            if let Some(matching) = matching
                && !matching.contains(&r.get::<_, String>(7)?)
            {
                return Ok(None);
            }
            Ok(Some((
                r.get::<_, i64>(0)?,
                BookingPart {
                    category_id: r.get(1)?,
                    category_name: r.get::<_, Option<String>>(2)?.unwrap_or_default(),
                    category_color_hex: r.get::<_, Option<String>>(3)?.unwrap_or_default(),
                    category_symbol: r.get::<_, Option<String>>(4)?.unwrap_or_default(),
                    amount_cents: r.get(5)?,
                    note: r.get(6)?,
                },
            )))
        })?;
        for row in rows {
            if let Some((tx, part)) = row? {
                parts.entry(tx).or_default().push(part);
            }
        }
        for b in chunk.iter_mut() {
            let Some(parts) = parts.remove(&b.id) else {
                continue;
            };
            let named: Vec<&BookingPart> =
                parts.iter().filter(|p| p.category_id.is_some()).collect();
            // the parts' names, also where an older version left a category of its own (#1662)
            if !named.is_empty() {
                let mut list: Vec<&str> = Vec::new();
                for p in &named {
                    if !list.contains(&p.category_name.as_str()) {
                        list.push(&p.category_name);
                    }
                }
                let first = |f: fn(&BookingPart) -> &String| {
                    named
                        .iter()
                        .map(|p| f(p))
                        .find(|v| !v.is_empty())
                        .cloned()
                        .unwrap_or_default()
                };
                b.category_name = list.join(", ");
                b.category_path = b.category_name.clone();
                b.category_color_hex = first(|p| &p.category_color_hex);
                b.category_symbol = first(|p| &p.category_symbol);
            }
            b.parts = parts;
        }
    }
    Ok(())
}

/// Everything a raw booking row needs to read like the booking list: category
/// names, merchant, flow (salary, own transfers, loans), domain overrides.
/// Only depends on the vault's data, so `ListCache` keeps it between calls.
pub(super) struct BookingFinisher {
    /// Refund link markers (#714); documentation only, no effect on sums.
    refunds: Arc<crate::refunds::Resolved>,
    language: crate::i18n::Lang,
    /// Effective role per category and whether it was chosen in GiroCrab (`Vault::category_roles`).
    category_roles: HashMap<i64, (CategoryRole, bool)>,
    paths: HashMap<i64, (String, String, String, String)>,
    salary_ibans: HashSet<String>,
    overrides: HashMap<String, String>,
    own_ibans: HashSet<String>,
    /// Both legs of detected bank ↔ payment-service transfers (#302).
    pair_transfers: HashSet<i64>,
    loan_links: HashMap<i64, i64>,
    paypal_accounts: HashSet<i64>,
    /// Merchant recognition with the user's changes (#1373).
    merchants: Arc<MerchantRules>,
}

impl BookingFinisher {
    fn load(
        db: &rusqlite::Connection,
        merchants: Arc<MerchantRules>,
        refunds: Arc<crate::refunds::Resolved>,
    ) -> Result<Self, CoreError> {
        let paths = Vault::category_paths(db)?;
        let category_roles = Vault::category_roles(db)?;
        let loan_links = crate::loans::link_map(db)?;
        let salary_ibans = crate::salary::marked_salary_ibans(db)?;
        let overrides = crate::insights::load_overrides(db)?;
        // Own IBANs: uncategorised bookings to / from them are transfers (Issue #94).
        let own_ibans = Vault::own_ibans(db)?;
        let pair_transfers = Vault::payment_service_transfer_ids(db)?;
        // PayPal accounts: linked to a PayPal connection, or imported without
        // one (MoneyMoney) and named after PayPal. Other payment services
        // (Uberspace, Amazon orders) must not read "PayPal".
        let paypal_accounts: HashSet<i64> = {
            let mut st = db.prepare(
                "SELECT a.id FROM accounts a
                   LEFT JOIN bank_connections c ON c.id = a.connection_id
                  WHERE a.kind = 'payment_service'
                    AND (c.connector = 'paypal'
                         OR (c.id IS NULL AND (lower(a.name) LIKE '%paypal%'
                                               OR lower(a.bank_name) LIKE '%paypal%')))",
            )?;

            st.query_map([], |r| r.get::<_, i64>(0))?
                .collect::<Result<_, _>>()?
        };
        Ok(Self {
            refunds,
            language: crate::i18n::current(),
            category_roles,
            paths,
            salary_ibans,
            overrides,
            own_ibans,
            pair_transfers,
            loan_links,
            paypal_accounts,
            merchants,
        })
    }

    /// With `visible` accounts (local interface, #136), a payment linked to a
    /// loan outside them reads as a transfer: the loan itself must not show.
    fn finish(&self, t: &mut Booking, visible: Option<&[i64]>) {
        self.finish_with(t, visible, true);
    }

    /// The flow of one part of the split booking `t`, which is not finished yet (#1662):
    /// the same rules with the part's amount and category. A loan link belongs to the
    /// whole payment, so it does not apply to a part.
    fn part_flow(&self, t: &Booking, part: &SplitPart) -> FlowKind {
        let mut p = t.clone();
        p.amount_cents = part.amount_cents;
        p.category_id = part.category_id;
        self.finish_with(&mut p, None, false);
        p.flow
    }

    fn finish_with(&self, t: &mut Booking, visible: Option<&[i64]>, loans: bool) {
        // like loan links: with `visible` accounts only links between visible bookings count,
        // so a refund on a hidden account never shows on a visible booking (CodeRabbit #1852)
        let scoped = visible.map(|v| self.refunds.summary_within(t.id, v));
        if let Some(s) = scoped
            .as_ref()
            .or_else(|| self.refunds.summaries.get(&t.id))
        {
            t.refund_marker = s.marker().into();
            t.refund_cents = s.refund_cents;
            t.refunded_cents = s.refunded_cents;
            t.split_count = s.split_count;
        }
        if let Some((name, path, color, sym)) = t.category_id.and_then(|c| self.paths.get(&c)) {
            t.category_name = name.clone();
            t.category_path = path.clone();
            t.category_color_hex = color.clone();
            t.category_symbol = sym.clone();
        }
        let (category_role, role_chosen) =
            match t.category_id.and_then(|c| self.category_roles.get(&c)) {
                Some(&(role, chosen)) => (Some(role), chosen),
                None => (None, false),
            };
        let transfer_category = category_role == Some(CategoryRole::Neutral);
        enrich(
            t,
            &self.merchants,
            self.paypal_accounts.contains(&t.account_id),
            category_role,
        );
        t.is_salary = crate::salary::is_salary(t, &self.salary_ibans);
        // A salary stays income although its booking text names a transfer
        // (comdirect: "Übertrag / Überweisung"); a transfer category still wins.
        if t.is_salary && t.flow == FlowKind::Transfer {
            t.flow = FlowKind::Income;
        }
        // An explicit category also beats the transfer wording of the booking
        // text: MoneyMoney types internal transfers "Umbuchung" (Issue #94), so
        // a categorised credit ("Sonstige Einnahmen") on the child's account
        // must stay income instead of silently dropping out of the Einnahmen
        // KPI. Uncategorised bookings keep the wording heuristic.
        if t.flow == FlowKind::Transfer && t.category_id.is_some() && !transfer_category {
            t.flow = if t.amount_cents > 0 {
                FlowKind::Income
            } else {
                FlowKind::Consumption
            };
        }
        // MoneyMoney imports can retain their category names without a built-in
        // GiroCrab category role. Recognise the specific security-purchase category
        // rather than treating every custom savings category as an investment.
        // This runs on reads, so previously imported bookings are covered too.
        // A role chosen in GiroCrab (#931) wins over the name.
        if !transfer_category
            && !role_chosen
            && ((t.amount_cents < 0
                && t.flow == FlowKind::Consumption
                && is_imported_security_purchase_category(&t.category_path))
                || (t.amount_cents > 0
                    && t.flow == FlowKind::Income
                    && is_security_sale_category(&t.category_path)))
        {
            t.flow = FlowKind::Investment;
        }
        if is_own_transfer(t, &self.own_ibans, transfer_category)
            || (self.pair_transfers.contains(&t.id)
                && t.category_id.is_none()
                && !matches!(t.flow, FlowKind::Investment | FlowKind::Perk))
        {
            t.flow = FlowKind::Transfer;
        }
        // a logo domain set by hand, unless the recognition (and with it every logo) is off
        if let Some(d) = self
            .overrides
            .get(&t.merchant.key)
            .filter(|_| self.merchants.enabled())
        {
            t.merchant.domain = d.clone();
            t.merchant.domain_candidates = vec![d.clone()];
            t.merchant.domain_source = "override".into();
            t.merchant_domain = Some(d.clone());
        }
        if loans && let Some(loan) = self.loan_links.get(&t.id) {
            t.flow = match visible {
                Some(v) if !v.contains(loan) => FlowKind::Transfer,
                _ => FlowKind::Loan,
            };
        }
        if t.flow == FlowKind::Investment
            && self.merchants.enabled()
            && !t.merchant.key.starts_with("u:")
            && ((t.amount_cents < 0 && is_imported_security_purchase_category(&t.category_path))
                || (t.amount_cents > 0 && is_security_sale_category(&t.category_path)))
            && let Some(name) = security_display_name(&t.purpose)
        {
            t.merchant.name = name.to_owned();
            t.merchant_name = name.to_owned();
            if !t.merchant.known && t.merchant.domain_source != "override" {
                t.merchant.is_person = false;
                t.merchant.sf_symbol = "chart.line.uptrend.xyaxis".into();
                if let Some((domain, color)) = security_issuer_logo(name) {
                    t.merchant.domain = domain.into();
                    t.merchant.domain_candidates = match domain {
                        "euwaxgold.de" => vec![
                            domain.into(),
                            "euwax-gold.de".into(),
                            "boerse-stuttgart.de".into(),
                        ],
                        "vaneck.com" => vec![domain.into(), "www.vaneck.com".into()],
                        _ => vec![domain.into()],
                    };
                    t.merchant.domain_source = "dictionary".into();
                    t.merchant.color_hex = color.into();
                    t.merchant_domain = Some(domain.into());
                    t.merchant_hex_color = color.into();
                } else if t.merchant.domain_source == "company" {
                    t.merchant.domain.clear();
                    t.merchant.domain_candidates.clear();
                    t.merchant.domain_source.clear();
                    t.merchant_domain = None;
                }
            }
        }
    }
}

impl Vault {
    /// IBANs of the live accounts, normalised (`DE89…`, no blanks); a blank
    /// one is left out, so it never matches bookings without a counterparty IBAN.
    pub(crate) fn own_ibans(
        db: &rusqlite::Connection,
    ) -> Result<std::collections::HashSet<String>, CoreError> {
        let mut st =
            db.prepare("SELECT iban FROM accounts WHERE iban IS NOT NULL AND deleted_ms IS NULL")?;
        let ibans = st
            .query_map([], |r| r.get::<_, String>(0))?
            .filter_map(Result::ok)
            .map(|i| normalize_iban(&i))
            .filter(|i| !i.is_empty())
            .collect();
        Ok(ibans)
    }

    /// WHERE clause (plus optional CTE, bound arguments and the KPI share
    /// expression) of a `BookingFilter`; shared by the list and bulk updates.
    #[allow(clippy::type_complexity)]
    pub(crate) fn filter_clauses(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<(String, String, Vec<Box<dyn ToSql>>, String), CoreError> {
        let f = self.filter_sql(db, filter)?;
        Ok((f.cte, f.where_sql, f.args, f.share_sql))
    }

    fn filter_sql(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<FilterSql, CoreError> {
        // linked refunds netted when the user chose so (#714), for links whose other booking
        // lies in the accounts this filter sums (`totals_set` in a totals context)
        let refund_scope = if self.refund_offsets_ready(db)? {
            let accounts: Vec<i64> = match totals_set(db, filter)? {
                Some(set) if set.is_empty() => vec![-1], // "none": nothing nets
                Some(set) => set.into_iter().collect(),
                None => filter.account_ids.clone(),
            };
            Some(crate::refunds::scope_sql(&accounts))
        } else {
            None
        };
        let mut wh: Vec<String> = vec![LIVE_BOOKINGS_SQL.into()];
        let mut args: Vec<Box<dyn ToSql>> = vec![];
        let mut cte = String::new();
        if !filter.account_ids.is_empty() {
            let ph: Vec<String> = filter
                .account_ids
                .iter()
                .map(|id| {
                    args.push(Box::new(*id));
                    format!("?{}", args.len())
                })
                .collect();
            let mut clause = format!("t.account_id IN ({})", ph.join(","));
            // Loan view: also surface bookings of other accounts (e.g. the Girokonto's
            // monthly "Zins / Tilgung" debits) that reference the loan's IBAN / account number.
            let loans: Vec<(i64, String, String)> = {
                let mut q = db
                    .prepare("SELECT id, iban, account_number FROM accounts WHERE kind = 'loan' AND deleted_ms IS NULL")?;
                let rows = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let loan_ids: Vec<i64> = loans.iter().map(|l| l.0).collect();
            for (id, iban, number) in loans.iter().filter(|l| filter.account_ids.contains(&l.0)) {
                let digits: String = number.chars().filter(|c| c.is_ascii_digit()).collect();
                let trimmed = digits.trim_start_matches('0').to_string();
                let mut ors: Vec<String> = Vec::new();
                if iban.len() >= 15 {
                    args.push(Box::new(iban.clone()));
                    ors.push(format!("t.counterparty_iban = ?{0} OR REPLACE(t.purpose,' ','') LIKE '%' || ?{0} || '%'", args.len()));
                }
                if trimmed.len() >= 6 {
                    args.push(Box::new(trimmed.clone()));
                    let n = args.len();
                    ors.push(format!(
                        "t.counterparty_iban LIKE '%' || ?{n} OR t.purpose LIKE '%' || ?{n} || '%'"
                    ));
                }
                // Only exact references (IBAN / full loan number) – no keyword or short-suffix
                // heuristics: those pulled unrelated bookings of every account into a loan.
                if !ors.is_empty() {
                    let own: Vec<String> = loan_ids.iter().map(|i| i.to_string()).collect();
                    clause.push_str(&format!(
                        " OR (t.account_id NOT IN ({}) AND ({}))",
                        own.join(","),
                        ors.join(" OR ")
                    ));
                }
                let _ = id;
            }
            // manual loans (#36): bookings linked by hand or by the loan's expression
            clause.push_str(&format!(
                " OR t.id IN (SELECT transaction_id FROM loan_links WHERE source != 'excluded' AND loan_account_id IN ({}))",
                filter.account_ids.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(",")
            ));
            wh.push(format!("({clause})"));
        }
        // Category filters follow `planning::effective_sql`: a split booking belongs
        // to the categories of its parts (never to its own category), and only the
        // parts of the filtered category count in the KPI sums (`share_sql`).
        let cat_match: Option<String> = if filter.uncategorized_only {
            Some("IS NULL".into())
        } else if let Some(cat) = filter.category_id {
            args.push(Box::new(cat));
            let n = args.len();
            if filter.include_subcategories {
                cte = format!(
                    "WITH RECURSIVE sub(id) AS (SELECT ?{n} UNION ALL SELECT c.id FROM categories c JOIN sub ON c.parent_id = sub.id WHERE c.deleted_ms IS NULL) "
                );
                Some("IN (SELECT id FROM sub)".into())
            } else {
                Some(format!("= ?{n}"))
            }
        } else {
            None
        };
        let share_sql = match &cat_match {
            Some(m) => {
                wh.push(category_match_sql(m));
                let (part, whole) = match &refund_scope {
                    Some(scope) => (
                        format!(" - refund_offset(t.id, sp.uuid, {scope})"),
                        format!(" - refund_offset(t.id, '', {scope})"),
                    ),
                    None => (String::new(), String::new()),
                };
                format!(
                    "COALESCE((SELECT SUM(sp.amount_cents{part}) FROM transaction_splits sp WHERE sp.transaction_id = t.id AND sp.category_id {m}), t.amount_cents{whole})"
                )
            }
            None => match &refund_scope {
                Some(scope) => format!("t.amount_cents - refund_offset_total(t.id, {scope})"),
                None => "t.amount_cents".to_string(),
            },
        };
        if let Some(from) = filter.date_from.as_ref().filter(|s| !s.is_empty()) {
            args.push(Box::new(from.clone()));
            wh.push(format!("t.booking_date >= ?{}", args.len()));
        }
        if let Some(to) = filter.date_to.as_ref().filter(|s| !s.is_empty()) {
            args.push(Box::new(to.clone()));
            wh.push(format!("t.booking_date <= ?{}", args.len()));
        }
        // tags (#228): every listed tag must be on the booking (AND)
        if filter.untagged_only {
            wh.push(
                "NOT EXISTS (SELECT 1 FROM transaction_tags x JOIN tags g ON g.id = x.tag_id \
                 WHERE x.transaction_id = t.id AND g.deleted_ms IS NULL)"
                    .into(),
            );
        } else {
            let mut tag_ids = filter.tag_ids.clone();
            tag_ids.sort_unstable();
            tag_ids.dedup();
            for tag in tag_ids {
                args.push(Box::new(tag));
                wh.push(format!(
                    "EXISTS (SELECT 1 FROM transaction_tags x WHERE x.transaction_id = t.id AND x.tag_id = ?{})",
                    args.len()
                ));
            }
        }
        match filter.checked {
            None => {}
            Some(true) => wh.push("t.checked != 0".into()),
            Some(false) => wh.push("t.checked = 0".into()),
        }
        match filter.direction {
            BookingDirection::All => {}
            BookingDirection::Income => wh.push("t.amount_cents > 0".into()),
            BookingDirection::Expense => wh.push("t.amount_cents < 0".into()),
        }
        // amount range (#357): by the absolute amount, the direction has its own filter
        if let Some(min) = filter.amount_min_cents {
            args.push(Box::new(min));
            wh.push(format!("ABS(t.amount_cents) >= ?{}", args.len()));
        }
        if let Some(max) = filter.amount_max_cents {
            args.push(Box::new(max));
            wh.push(format!("ABS(t.amount_cents) <= ?{}", args.len()));
        }
        if let Some(q) = filter
            .search
            .as_ref()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            // Spaced IBANs / account numbers ("DE89 3704 …"): one compact match
            // against counterparty and own-account numbers beats AND-of-fragments.
            // Only IBAN-shaped (CCdd…) or digit-only queries – not "Miete 500".
            let compact_all: String = q
                .chars()
                .filter(|c| !c.is_whitespace())
                .collect::<String>()
                .to_uppercase();
            let account_like = is_account_number_query(&compact_all);
            if account_like {
                let like = format!(
                    "%{}%",
                    compact_all
                        .replace('\\', "\\\\")
                        .replace('%', "\\%")
                        .replace('_', "\\_")
                );
                args.push(Box::new(like));
                let n = args.len();
                wh.push(format!(
                    "(REPLACE(UPPER(t.counterparty_iban), ' ', '') LIKE ?{n} ESCAPE '\\' \
                     OR REPLACE(UPPER(IFNULL(a.iban, '')), ' ', '') LIKE ?{n} ESCAPE '\\' \
                     OR REPLACE(UPPER(IFNULL(a.account_number, '')), ' ', '') LIKE ?{n} ESCAPE '\\')"
                ));
            } else {
                let merchants = self.merchant_rules(db)?;
                let mut ors = Vec::new();
                for term in q.split_whitespace() {
                    let like = format!(
                        "%{}%",
                        term.replace('\\', "\\\\")
                            .replace('%', "\\%")
                            .replace('_', "\\_")
                    );
                    args.push(Box::new(like));
                    let n = args.len();
                    let mut alt = format!(
                        "(t.counterparty LIKE ?{n} ESCAPE '\\' OR t.purpose LIKE ?{n} ESCAPE '\\' OR t.booking_text LIKE ?{n} ESCAPE '\\' \
                         OR t.counterparty_iban LIKE ?{n} ESCAPE '\\' OR cat.name LIKE ?{n} ESCAPE '\\' OR a.name LIKE ?{n} ESCAPE '\\' \
                         OR t.note LIKE ?{n} ESCAPE '\\'"
                    );
                    let compact: String = term
                        .chars()
                        .filter(|c| !c.is_whitespace())
                        .collect::<String>()
                        .to_uppercase();
                    if compact.chars().any(|c| c.is_ascii_digit()) {
                        let clike = format!(
                            "%{}%",
                            compact
                                .replace('\\', "\\\\")
                                .replace('%', "\\%")
                                .replace('_', "\\_")
                        );
                        args.push(Box::new(clike));
                        let c = args.len();
                        alt.push_str(&format!(
                            " OR REPLACE(UPPER(t.counterparty_iban), ' ', '') LIKE ?{c} ESCAPE '\\' \
                             OR REPLACE(UPPER(IFNULL(a.iban, '')), ' ', '') LIKE ?{c} ESCAPE '\\' \
                             OR REPLACE(UPPER(IFNULL(a.account_number, '')), ' ', '') LIKE ?{c} ESCAPE '\\'"
                        ));
                        if let Ok(cents) = parse_cents(term) {
                            args.push(Box::new(cents.abs()));
                            alt.push_str(&format!(" OR ABS(t.amount_cents) = ?{}", args.len()));
                        }
                    }
                    // The shown merchant name (#1373): an own merchant's name or a bundled
                    // one ("Amazon" for "AMZN Mktp") is in no booking text.
                    if let Some(ids) = self.shown_merchant_ids(db, &merchants, term)? {
                        args.push(Box::new(ids));
                        alt.push_str(&format!(
                            " OR t.id IN (SELECT value FROM json_each(?{}))",
                            args.len()
                        ));
                    }
                    alt.push(')');
                    ors.push(alt);
                }
                wh.push(ors.join(" AND "));
            }
        }
        // A split part's share (#1662): its amount minus the refunds netted on that part;
        // under a category filter only the parts of that category.
        let part_share_sql = match &refund_scope {
            Some(scope) => format!("sp.amount_cents - refund_offset(t.id, sp.uuid, {scope})"),
            None => "sp.amount_cents".into(),
        };
        let part_condition = cat_match
            .as_ref()
            .map(|m| format!(" AND sp.category_id {m}"))
            .unwrap_or_default();
        let parts_as_stored = cat_match.is_none() && refund_scope.is_none();
        Ok(FilterSql {
            cte,
            where_sql: wh.join(" AND "),
            args,
            share_sql,
            part_share_sql,
            part_condition,
            parts_as_stored,
        })
    }

    /// The parts of the split bookings a filter (`f`) keeps, by booking, in their order;
    /// under a category filter only the parts of that category (#1662).
    fn split_parts(
        db: &rusqlite::Connection,
        f: &FilterSql,
    ) -> Result<HashMap<i64, Vec<SplitPart>>, CoreError> {
        let sql = format!(
            "{}SELECT sp.transaction_id, sp.uuid, sp.category_id, sp.amount_cents, {} {SPLIT_PARTS_FROM_SQL}
              WHERE {}{} ORDER BY sp.position, sp.id",
            f.cte, f.part_share_sql, f.where_sql, f.part_condition
        );
        let mut stmt = db.prepare(&sql)?;
        let mut rows = stmt.query(params_from_iter(f.args.iter().map(|b| b.as_ref())))?;
        let mut out: HashMap<i64, Vec<SplitPart>> = HashMap::new();
        while let Some(r) = rows.next()? {
            out.entry(r.get(0)?).or_default().push(SplitPart {
                uuid: r.get(1)?,
                category_id: r.get(2)?,
                amount_cents: r.get(3)?,
                share: r.get(4)?,
            });
        }
        Ok(out)
    }

    fn set_checked_ids(
        tx: &rusqlite::Connection,
        ids: &[i64],
        checked: bool,
    ) -> Result<(), CoreError> {
        let now = crate::dates::now_ms();
        for chunk in ids.chunks(500) {
            let ph = vec!["?"; chunk.len()].join(",");
            let sql =
                format!("UPDATE transactions SET checked = ?1, checked_ms = ?2 WHERE id IN ({ph})");
            let mut owned: Vec<Box<dyn ToSql>> = vec![Box::new(checked as i64), Box::new(now)];
            owned.extend(chunk.iter().map(|id| Box::new(*id) as Box<dyn ToSql>));
            tx.execute(&sql, params_from_iter(owned.iter().map(|b| b.as_ref())))?;
        }
        Ok(())
    }
}

impl Vault {
    /// Bookings of `filter` after the keyset cursor `after` = (booking_date, id),
    /// newest first, at most `limit` (0 = all); for the local read-only interface
    /// (#136). SQL cuts the page, so only its rows are enriched (`list_transactions`
    /// enriches the whole filter on every page). `scope`, `merchant_key`, `limit`,
    /// `offset` and `whole_days` of `filter` are ignored. `only_accounts` is a hard
    /// limit on the booking's own account: the loan view behind
    /// `filter.account_ids` also pulls in bookings of other accounts. `visible`:
    /// the accounts the caller may see (`BookingFinisher::finish`). Takes the
    /// caller's connection, so several reads can share one lock.
    pub(crate) fn booking_page_after(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
        only_accounts: &[i64],
        visible: &[i64],
        after: Option<(&str, i64)>,
        limit: u32,
    ) -> Result<Vec<Booking>, CoreError> {
        if only_accounts.is_empty() {
            return Ok(Vec::new());
        }
        let (cte, mut where_sql, mut args, share_sql) = self.filter_clauses(db, filter)?;
        let ph: Vec<String> = only_accounts
            .iter()
            .map(|id| {
                args.push(Box::new(*id));
                format!("?{}", args.len())
            })
            .collect();
        // `+`: walk `tx_date_id` newest first and stop at the page end, instead of
        // collecting and sorting every booking of the accounts.
        where_sql.push_str(&format!(" AND +t.account_id IN ({})", ph.join(",")));
        if let Some((date, id)) = after {
            args.push(Box::new(date.to_string()));
            let d = args.len();
            args.push(Box::new(id));
            where_sql.push_str(&format!(
                " AND (t.booking_date < ?{d} OR (t.booking_date = ?{d} AND t.id < ?{}))",
                args.len()
            ));
        }
        let mut sql = booking_select(&cte, &where_sql, &share_sql);
        if limit > 0 {
            sql.push_str(&format!(" LIMIT {limit}"));
        }
        self.finished_bookings(
            db,
            &sql,
            params_from_iter(args.iter().map(|b| b.as_ref())),
            Some(visible),
        )
    }

    /// Enriched bookings (with tags) of the rows `where_sql` selects, newest
    /// first. Only these rows are finished, so small results stay cheap
    /// (`list_transactions` finishes every row of its filter).
    pub(crate) fn bookings_where(
        &self,
        db: &rusqlite::Connection,
        where_sql: &str,
        params: impl rusqlite::Params,
    ) -> Result<Vec<Booking>, CoreError> {
        let sql = booking_select(
            "",
            &format!("{LIVE_BOOKINGS_SQL} AND ({where_sql})"),
            "t.amount_cents",
        );
        self.finished_bookings(db, &sql, params, None)
    }

    /// `bookings_where` for explicit ids, newest first.
    pub(crate) fn bookings_by_ids(
        &self,
        db: &rusqlite::Connection,
        ids: &[i64],
    ) -> Result<Vec<Booking>, CoreError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        self.bookings_where(db, &format!("t.id IN ({})", sql_int_list(ids)), [])
    }

    /// Finishes every booking of `filter` newest first and hands it to `visit`
    /// with what it adds to the sums: its flow and KPI share (the full amount, or with a
    /// category filter only the split parts of that category), and for a split booking
    /// each part with its own flow and share (#1662). Applies what SQL can't (`keeps`;
    /// a split booking stays when one of its parts passes, and only those parts count);
    /// when the class cache is filled, the rows it drops are never finished. Collects
    /// nothing and loads no tags, so callers that count or sum skip both.
    /// `limit`, `offset` and `whole_days` are ignored.
    pub(crate) fn visit_bookings(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
        visit: impl FnMut(&[(FlowKind, i64)], Booking),
    ) -> Result<(), CoreError> {
        let f = self.filter_sql(db, filter)?;
        self.visit_bookings_matching(db, filter, &f, None, visit)
    }

    /// The same visit, optionally recording the exact parts that pass for CSV export.
    fn visit_bookings_matching(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
        f: &FilterSql,
        mut matching: Option<&mut HashSet<String>>,
        mut visit: impl FnMut(&[(FlowKind, i64)], Booking),
    ) -> Result<(), CoreError> {
        let sql = booking_select(&f.cte, &f.where_sql, &f.share_sql);
        let args = params_from_iter(f.args.iter().map(|b| b.as_ref()));
        let cached = self.cached_booking_classes(db);
        // the rows the class cache drops are skipped only where the filter needs a class
        let skips = filters_by_class(filter);
        // parts that count with their stored amount: the class cache has them, when filled
        let stored = cached.as_ref().filter(|_| f.parts_as_stored);
        let finisher = self.booking_finisher(db)?;
        let mut split: Option<HashMap<i64, Vec<SplitPart>>> = None;
        if stored.is_none() {
            split = Some(Self::split_parts(db, f)?);
        }
        let mut stmt = db.prepare(&sql)?;
        let mut rows = stmt.query(args)?;
        let mut kept = Vec::new();
        while let Some(row) = rows.next()? {
            let id: i64 = row.get(0)?;
            let class = cached.as_ref().and_then(|c| c.get(&id));
            if skips && class.is_some_and(|c| !c.kept_by(filter)) {
                continue;
            }
            let (share, mut t) = booking_from_row(row)?;
            let parts: Option<Vec<(&str, FlowKind, i64)>> = match stored.and_then(|c| c.get(&id)) {
                Some(c) => (!c.parts.is_empty()).then(|| {
                    c.parts
                        .iter()
                        .map(|(uuid, flow, cents)| (uuid.as_ref(), *flow, *cents))
                        .collect()
                }),
                None => {
                    // the parts take the booking before `finish`: their own amount and
                    // category (the class cache has their flows already)
                    if split.is_none() {
                        split = Some(Self::split_parts(db, f)?);
                    }
                    split.as_ref().and_then(|s| s.get(&id)).map(|parts| {
                        parts
                            .iter()
                            .map(|p| {
                                let flow = class.and_then(|c| c.part_flow(&p.uuid));
                                (
                                    p.uuid.as_str(),
                                    flow.unwrap_or_else(|| finisher.part_flow(&t, p)),
                                    p.share,
                                )
                            })
                            .collect()
                    })
                }
            };
            finisher.finish(&mut t, None);
            match parts {
                None => {
                    if keeps(filter, t.flow, &t.merchant.key) {
                        visit(&[(t.flow, share)], t);
                    }
                }
                Some(parts) => {
                    kept.clear();
                    for (uuid, flow, share) in parts {
                        if keeps(filter, flow, &t.merchant.key) {
                            kept.push((flow, share));
                            if let Some(matches) = matching.as_deref_mut() {
                                matches.insert(uuid.to_owned());
                            }
                        }
                    }
                    if !kept.is_empty() {
                        visit(&kept, t);
                    }
                }
            }
        }
        Ok(())
    }

    /// The parts of the split bookings among `ids`, each with its own flow and stored
    /// amount, by booking (#1662); other ids have no entry. For callers that sum finished
    /// bookings themselves (local interface `summary`): from the class cache when it is
    /// filled, else only these bookings are read again and their parts classified.
    pub(crate) fn split_part_flows(
        &self,
        db: &rusqlite::Connection,
        ids: &[i64],
    ) -> Result<HashMap<i64, Vec<(FlowKind, i64)>>, CoreError> {
        if ids.is_empty() {
            return Ok(HashMap::new());
        }
        // the classes cover every live booking of this connection's data
        if let Some(classes) = self.cached_booking_classes(db) {
            return Ok(ids
                .iter()
                .filter_map(|id| {
                    let class = classes.get(id).filter(|c| !c.parts.is_empty())?;
                    Some((*id, class.part_shares(None)?))
                })
                .collect());
        }
        let mut parts: HashMap<i64, Vec<SplitPart>> = HashMap::new();
        let mut stmt = db.prepare(&format!(
            "SELECT transaction_id, uuid, category_id, amount_cents FROM transaction_splits \
             WHERE transaction_id IN ({}) ORDER BY position, id",
            sql_int_list(ids)
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let amount_cents = r.get(3)?;
            parts.entry(r.get(0)?).or_default().push(SplitPart {
                uuid: r.get(1)?,
                category_id: r.get(2)?,
                amount_cents,
                share: amount_cents,
            });
        }
        if parts.is_empty() {
            return Ok(HashMap::new());
        }
        let split: Vec<i64> = parts.keys().copied().collect();
        let finisher = self.booking_finisher(db)?;
        let sql = booking_select(
            "",
            &format!("t.id IN ({})", sql_int_list(&split)),
            "t.amount_cents",
        );
        let mut stmt = db.prepare(&sql)?;
        let mut out = HashMap::new();
        for row in stmt.query_map([], booking_from_row)? {
            // the parts take the booking before `finish`, like in `visit_bookings`
            let (_, t) = row?;
            let Some(parts) = parts.get(&t.id) else {
                continue;
            };
            let flows = parts
                .iter()
                .map(|p| (finisher.part_flow(&t, p), p.amount_cents))
                .collect();
            out.insert(t.id, flows);
        }
        Ok(out)
    }

    /// Every finished booking of `filter`, without tags.
    pub(crate) fn collect_bookings(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<Vec<Booking>, CoreError> {
        let mut out = Vec::new();
        self.visit_bookings(db, filter, |_, b| out.push(b))?;
        Ok(out)
    }

    /// Finished bookings (with tags) of a `booking_select`.
    fn finished_bookings(
        &self,
        db: &rusqlite::Connection,
        sql: &str,
        params: impl rusqlite::Params,
        visible: Option<&[i64]>,
    ) -> Result<Vec<Booking>, CoreError> {
        let finisher = self.booking_finisher(db)?;
        let mut stmt = db.prepare(sql)?;
        let mut out = stmt
            .query_map(params, booking_from_row)?
            .map(|row| {
                let (_, mut t) = row?;
                finisher.finish(&mut t, visible);
                Ok(t)
            })
            .collect::<Result<Vec<_>, CoreError>>()?;
        attach_tags(db, &mut out)?;
        attach_split_categories(db, &mut out)?;
        Ok(out)
    }
}

/// Writes a category the user chose (`None` = uncategorised) for one booking.
pub(crate) fn write_manual_category(
    conn: &rusqlite::Connection,
    transaction_id: i64,
    category_id: Option<i64>,
) -> Result<(), CoreError> {
    let n = conn.execute(
        // never behind the stamp a split or another device's clock left (#1662)
        "UPDATE transactions SET category_id = ?1, rule_id = NULL, category_source = CASE WHEN ?1 IS NULL THEN 'none' ELSE 'manual' END, category_ms = MAX(category_ms + 1, ?3) WHERE id = ?2",
        params![category_id, transaction_id, crate::dates::now_ms()],
    )?;
    if n == 0 {
        return Err(CoreError::NotFound {
            what: trf("Buchung {0}", &[&transaction_id]),
        });
    }
    Ok(())
}

/// `filter` has parts SQL can't apply: they need each booking's flow or merchant.
pub(crate) fn filters_by_class(filter: &BookingFilter) -> bool {
    filter.scope != BookingScope::All || filter.merchant_key.is_some() || filter.uncategorized_only
}

/// Whether a booking of `flow` and `merchant` passes the parts of `filter` SQL
/// can't apply: scope, merchant and the own transfers "Ohne Kategorie" leaves out.
fn keeps(filter: &BookingFilter, flow: FlowKind, merchant: &str) -> bool {
    let in_scope = match filter.scope {
        BookingScope::All => true,
        BookingScope::Everyday => !matches!(flow, FlowKind::Investment | FlowKind::Perk),
        BookingScope::Investments => matches!(flow, FlowKind::Investment | FlowKind::Perk),
    };
    // Detected own transfers are no open work for "Ohne Kategorie" (#302).
    let hidden_transfer = filter.uncategorized_only && flow == FlowKind::Transfer;
    in_scope && !hidden_transfer && filter.merchant_key.as_deref().is_none_or(|k| k == merchant)
}

/// Bookings that are neither deleted nor on a deleted account (`t`, `a`).
pub(crate) const LIVE_BOOKINGS_SQL: &str = "t.deleted_ms IS NULL AND a.deleted_ms IS NULL";

/// Entries the bank reported as not booked yet (`pending-…` external id).
pub(crate) const PENDING_SQL: &str =
    "(t.external_id LIKE 'pending-%' OR t.external_id LIKE 'advanzia-hold-%')";

/// `values` as an inlined SQL list ("1,2,3"): integers can't inject, and one
/// statement keeps its ORDER BY without chunking around the parameter limit.
pub(crate) fn sql_int_list(values: &[i64]) -> String {
    let values: Vec<String> = values.iter().map(i64::to_string).collect();
    values.join(",")
}

/// The `booking_columns` SELECT of `where_sql` in list order, newest first.
fn booking_select(cte: &str, where_sql: &str, share_sql: &str) -> String {
    format!(
        "{cte}SELECT {} {BOOKING_FROM_SQL} WHERE {where_sql} ORDER BY t.booking_date DESC, t.id DESC",
        booking_columns(share_sql)
    )
}

#[uniffi::export]
impl Vault {
    /// Marks every booking matching `filter` as checked / unchecked in one
    /// SQL update (GitHub #236; with a scope or merchant filter the ids come
    /// from the enriched bookings first). Returns the ids that actually changed,
    /// so the caller can undo exactly those.
    pub fn set_checked_for_filter(
        &self,
        filter: BookingFilter,
        checked: bool,
    ) -> Result<Vec<i64>, CoreError> {
        // Filters on the enriched booking (`filters_by_class`): take the ids from
        // `visit_bookings`, so the update touches exactly what the list shows.
        if filters_by_class(&filter) {
            let mut ids = Vec::new();
            self.visit_bookings(&*self.db()?, &filter, |_, b| {
                if b.checked != checked {
                    ids.push(b.id);
                }
            })?;
            self.set_checked_for_ids(ids.clone(), checked)?;
            return Ok(ids);
        }
        let mut db = self.db()?;
        let (cte, where_sql, args, _) = self.filter_clauses(&db, &filter)?;
        let tx = db.transaction()?;
        let ids: Vec<i64> = {
            let sql = format!(
                "{cte}SELECT t.id FROM transactions t JOIN accounts a ON a.id = t.account_id \
                 LEFT JOIN categories cat ON cat.id = t.category_id AND cat.deleted_ms IS NULL \
                 WHERE {where_sql} AND (t.checked != 0) != ?{}",
                args.len() + 1
            );
            let mut stmt = tx.prepare(&sql)?;
            let mut all: Vec<&dyn ToSql> = args.iter().map(|b| b.as_ref()).collect();
            let flag = checked as i64;
            all.push(&flag);
            let rows = stmt.query_map(all.as_slice(), |r| r.get::<_, i64>(0))?;
            rows.collect::<Result<_, _>>()?
        };
        Self::set_checked_ids(&tx, &ids, checked)?;
        tx.commit()?;
        Ok(ids)
    }

    /// Sets `checked` for explicit ids (undo of `set_checked_for_filter`).
    pub fn set_checked_for_ids(&self, ids: Vec<i64>, checked: bool) -> Result<(), CoreError> {
        let mut db = self.db()?;
        let tx = db.transaction()?;
        Self::set_checked_ids(&tx, &ids, checked)?;
        tx.commit()?;
        Ok(())
    }

    /// Number of bookings matching `filter` (`limit`/`offset` ignored) as one SQL
    /// count, without enriching every row like `list_transactions` (#266). Scope,
    /// merchant and "Ohne Kategorie" (which leaves out detected own transfers,
    /// #302) depend on each booking's class: those filters count like the list.
    pub fn count_transactions(&self, filter: BookingFilter) -> Result<u32, CoreError> {
        if filters_by_class(&filter) {
            return Ok(self.list_page(filter, false)?.total_count);
        }
        let db = self.db()?;
        let (cte, where_sql, args, _) = self.filter_clauses(&db, &filter)?;
        let sql = format!(
            "{cte}SELECT count(*) FROM transactions t JOIN accounts a ON a.id = t.account_id \
             LEFT JOIN categories cat ON cat.id = t.category_id AND cat.deleted_ms IS NULL \
             WHERE {where_sql}"
        );
        let n: i64 = db.query_row(
            &sql,
            params_from_iter(args.iter().map(|b| b.as_ref())),
            |r| r.get(0),
        )?;
        Ok(n as u32)
    }

    pub fn list_transactions(&self, filter: BookingFilter) -> Result<BookingPage, CoreError> {
        self.list_page(filter, true)
    }

    /// Ids of the categories that hold bookings of the booking `scope`, matched like
    /// `category_match_sql`: an unsplit booking by its own category, a split booking only by
    /// the categories of its parts in the scope (its own category then holds none of it). The
    /// sidebar shows them while the filter is on, so no category is picked blind and ends in
    /// "Keine Buchungen". Reads ids and categories against `booking_classes`, which a list of
    /// the same vault state shares: call it off the main thread, on scope changes and
    /// category reloads.
    pub fn categories_in_scope(&self, scope: BookingScope) -> Result<Vec<i64>, CoreError> {
        let db = self.db()?;
        let classes = self.booking_classes(&db)?;
        let filter = BookingFilter {
            scope,
            ..Default::default()
        };
        let f = self.filter_sql(&db, &filter)?;
        let split = Self::split_parts(&db, &f)?;
        let mut ids = std::collections::BTreeSet::new();
        for (booking, parts) in &split {
            let class = classes.get(booking);
            for part in parts {
                let kept = class.is_none_or(|c| {
                    c.part_flow(&part.uuid)
                        .is_none_or(|flow| keeps(&filter, flow, &c.merchant))
                });
                if let Some(c) = part.category_id.filter(|_| kept) {
                    ids.insert(c);
                }
            }
        }
        let sql = format!(
            "{}SELECT t.id, cat.id {BOOKING_FROM_SQL} WHERE {} AND cat.id IS NOT NULL",
            f.cte, f.where_sql
        );
        let mut stmt = db.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(f.args.iter().map(|b| b.as_ref())), |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        })?;
        for row in rows {
            let (booking, category) = row?;
            let kept = !split.contains_key(&booking)
                && classes
                    .get(&booking)
                    .is_none_or(|c| keeps(&filter, c.flow, &c.merchant));
            if kept {
                ids.insert(category);
            }
        }
        Ok(ids.into_iter().collect())
    }

    /// `flow_other_currencies` for the plain selection of `selection_flow`: accounts and period.
    /// `respect_in_total`: in a totals context (#337) only the effective total
    /// set contributes — the same rule as the EUR sums this figure supplements.
    #[uniffi::method(default(respect_in_total = false))]
    pub fn selection_flow_other_currencies(
        &self,
        account_ids: Vec<i64>,
        date_from: Option<String>,
        date_to: Option<String>,
        respect_in_total: bool,
    ) -> Result<Vec<CurrencyFlow>, CoreError> {
        self.flow_other_currencies(BookingFilter {
            account_ids,
            date_from,
            date_to,
            respect_in_total,
            ..Default::default()
        })
    }

    /// The KPI tiles of the currencies other than EUR (#1049) for the same filter: what the page
    /// sums leave out. Empty for a single account; no scan when no booking has another currency.
    /// In a totals context (#337) only the effective total set contributes.
    pub fn flow_other_currencies(
        &self,
        filter: BookingFilter,
    ) -> Result<Vec<CurrencyFlow>, CoreError> {
        if filter.account_ids.len() == 1 {
            return Ok(Vec::new());
        }
        // one guard for both reads, so eligibility and bookings stay consistent
        let db = self.db()?;
        if !crate::planning::has_other_currencies(&db)? {
            return Ok(Vec::new());
        }
        // the same effective set as the EUR page sums (#337): the totals set
        // intersected with the selection
        let totals = totals_set(&db, &filter)?;
        let mut per: std::collections::BTreeMap<String, SelectionFlow> = Default::default();
        self.visit_bookings(&db, &filter, |parts, t| {
            if !crate::planning::counts_in_sums(filter.account_ids.len(), &t.currency)
                && totals
                    .as_ref()
                    .is_none_or(|set| set.contains(&t.account_id))
            {
                let sums = per.entry(t.currency.to_uppercase()).or_default();
                for &(flow, share) in parts {
                    sums.add(flow, share);
                }
            }
        })?;
        Ok(per
            .into_iter()
            .map(|(currency, f)| CurrencyFlow {
                currency,
                consumption_cents: f.consumption_cents,
                invested_cents: f.invested_cents,
                income_cents: f.income_cents,
            })
            .filter(|f| f.consumption_cents != 0 || f.invested_cents != 0 || f.income_cents != 0)
            .collect())
    }
}

impl Vault {
    /// `(booking id, KPI share)` of every booking `filter` keeps, the parts SQL can't
    /// apply (`keeps`) taken from `booking_classes`; for aggregates over a filter that
    /// `filters_by_class` (tag totals, #228). A split booking is kept when one of its
    /// parts passes, and its share is the sum of those parts (#1662), like in the list.
    /// Bookings in other currencies stay kept (for `booking_count`) with share `0` when
    /// `counts_in_sums` excludes them (#569, #2335).
    pub(crate) fn kept_shares(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<Vec<(i64, i64)>, CoreError> {
        let classes = self.booking_classes(db)?;
        let f = self.filter_sql(db, filter)?;
        let sql = format!(
            "{}SELECT t.id, {}, t.currency {BOOKING_FROM_SQL} WHERE {}",
            f.cte, f.share_sql, f.where_sql
        );
        let split = if f.parts_as_stored {
            HashMap::new()
        } else {
            Self::split_parts(db, &f)?
        };
        let mut stmt = db.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(f.args.iter().map(|b| b.as_ref())), |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        let account_count = if filter.account_ids.len() <= 1 {
            filter.account_ids.len()
        } else {
            filter
                .account_ids
                .iter()
                .copied()
                .collect::<HashSet<_>>()
                .len()
        };
        let mut out = Vec::new();
        for row in rows {
            let (id, share, currency) = row?;
            // the classes cover every live booking of this connection's data
            let Some(c) = classes.get(&id) else {
                continue;
            };
            let counts = crate::planning::counts_in_sums(account_count, &currency);
            if c.parts.is_empty() {
                if keeps(filter, c.flow, &c.merchant) {
                    out.push((id, if counts { share } else { 0 }));
                }
                continue;
            }
            let ours =
                (!f.parts_as_stored).then(|| split.get(&id).map(Vec::as_slice).unwrap_or_default());
            // A part the class lacks can't happen here: classes and parts are read at the same
            // data stamp. Where it could, the list falls back to the full path instead
            // (`list_page_cached`); a sum without that fallback leaves the booking out.
            let kept: Vec<i64> = c
                .part_shares(ours)
                .unwrap_or_default()
                .into_iter()
                .filter(|(flow, _)| keeps(filter, *flow, &c.merchant))
                .map(|(_, share)| share)
                .collect();
            if !kept.is_empty() {
                out.push((id, if counts { kept.iter().sum() } else { 0 }));
            }
        }
        Ok(out)
    }
}

/// The SQL of a `BookingFilter` (`Vault::filter_sql`).
struct FilterSql {
    cte: String,
    where_sql: String,
    args: Vec<Box<dyn ToSql>>,
    /// A booking's KPI share: its amount, or under a category filter its matching parts.
    share_sql: String,
    /// A split part's KPI share (`sp`), and what keeps only the parts a category filter
    /// matches.
    part_share_sql: String,
    part_condition: String,
    /// Every part counts with its stored amount (no category filter, no netted refund):
    /// the class cache holds what the light path needs, no query.
    parts_as_stored: bool,
}

/// One part of a split booking as a filter sees it (`Vault::split_parts`).
pub(crate) struct SplitPart {
    uuid: String,
    category_id: Option<i64>,
    amount_cents: i64,
    /// Its KPI share: the amount, without refunds netted on this part.
    share: i64,
}

/// What filters and sums need of a booking that only exists after
/// `BookingFinisher::finish`.
pub(crate) struct BookingClass {
    pub(crate) flow: FlowKind,
    pub(crate) merchant: Arc<str>,
    /// The shown merchant name in lower case, for the search (#1373).
    pub(crate) name: Arc<str>,
    /// A split booking's parts (uuid, flow, stored amount; #1662); they count instead of
    /// `flow`.
    parts: Box<[(Box<str>, FlowKind, i64)]>,
}

impl BookingClass {
    /// Whether `filter` keeps the booking: a split one when one of its parts passes.
    fn kept_by(&self, filter: &BookingFilter) -> bool {
        if self.parts.is_empty() {
            keeps(filter, self.flow, &self.merchant)
        } else {
            self.parts
                .iter()
                .any(|(_, flow, _)| keeps(filter, *flow, &self.merchant))
        }
    }

    fn part_flow(&self, uuid: &str) -> Option<FlowKind> {
        self.parts
            .iter()
            .find(|(u, _, _)| &**u == uuid)
            .map(|(_, flow, _)| *flow)
    }

    /// The parts of a split booking with their flow and share: the stored amounts, or
    /// the parts `split_parts` read for a filter that needs them (`parts_as_stored`
    /// false). `None` when one of them is missing from the class.
    fn part_shares(&self, split: Option<&[SplitPart]>) -> Option<Vec<(FlowKind, i64)>> {
        match split {
            None => Some(
                self.parts
                    .iter()
                    .map(|(_, flow, cents)| (*flow, *cents))
                    .collect(),
            ),
            Some(parts) => parts
                .iter()
                .map(|p| self.part_flow(&p.uuid).map(|flow| (flow, p.share)))
                .collect(),
        }
    }
}

/// The sums of a booking page; a split booking adds each part with its own flow (#1662).
#[derive(Default)]
struct PageSums {
    income: i64,
    expense: i64,
    consumption: i64,
    investment: i64,
    perk: i64,
    flow: SelectionFlow,
}

impl PageSums {
    /// One KPI definition (`kpi_side`) for the page sums and `SelectionFlow`; transfers
    /// between own accounts are neutral (else counted on both sides).
    fn add(&mut self, flow: FlowKind, share: i64) {
        match kpi_side(flow, share) {
            KpiSide::Income => self.income += share,
            KpiSide::Expense => self.expense += share,
            KpiSide::Neutral => {}
        }
        match flow {
            FlowKind::Consumption => self.consumption += share,
            FlowKind::Investment => self.investment += share,
            FlowKind::Perk => self.perk += share,
            _ => {}
        }
        self.flow.add(flow, share);
    }

    fn page(self, transactions: Vec<Booking>, total_count: u32) -> BookingPage {
        BookingPage {
            transactions,
            total_count,
            income_cents: self.income,
            expense_cents: self.expense,
            consumption_cents: self.consumption,
            investment_cents: self.investment,
            perk_cents: self.perk,
            flow: self.flow,
            running_balances: Vec::new(),
            day_balances: Vec::new(),
        }
    }
}

type BookingClasses = Arc<HashMap<i64, BookingClass>>;

/// Per-vault work every booking list repeats, valid for one state of the data
/// ([`DataStamp`](super::cache::DataStamp): any write that can move a flow, a merchant or a
/// category, and a restore, changes it).
#[derive(Default)]
pub(crate) struct ListCache(Mutex<ListCacheState>);

#[derive(Default)]
struct ListCacheState {
    stamp: DataStamp,
    finisher: Option<Arc<BookingFinisher>>,
    classes: Option<BookingClasses>,
}

impl ListCache {
    /// The entries built at `stamp`; emptied first when the data changed since.
    fn at(&self, stamp: DataStamp) -> MutexGuard<'_, ListCacheState> {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if state.stamp != stamp {
            *state = ListCacheState {
                stamp,
                ..Default::default()
            };
        }
        state
    }

    /// Stores into the entries of `stamp`, unless a transaction is open: its
    /// rollback would not lower the count, so entries built from its data would
    /// outlive it.
    fn keep(
        &self,
        db: &rusqlite::Connection,
        stamp: DataStamp,
        put: impl FnOnce(&mut ListCacheState),
    ) {
        if db.is_autocommit() {
            put(&mut self.at(stamp));
        }
    }
}

impl Vault {
    /// The `BookingFinisher` of the vault's current data. Built outside the cache lock:
    /// the caller holds the connection, so nobody else builds one meanwhile.
    fn booking_finisher(
        &self,
        db: &rusqlite::Connection,
    ) -> Result<Arc<BookingFinisher>, CoreError> {
        let stamp = self.data_stamp(db);
        if let Some(finisher) = self
            .list_cache
            .at(stamp)
            .finisher
            .clone()
            .filter(|f| f.language == crate::i18n::current())
        {
            return Ok(finisher);
        }
        let finisher = Arc::new(BookingFinisher::load(
            db,
            self.merchant_rules(db)?,
            self.refund_markers(db)?,
        )?);
        self.list_cache
            .keep(db, stamp, |s| s.finisher = Some(finisher.clone()));
        Ok(finisher)
    }

    /// Flow and merchant key of every live booking. Built once with the full enrichment
    /// (the cost `list_transactions` used to pay on every call) and reused until a write
    /// changes the vault: switching account, period, filter or scrolling then reads ids and
    /// amounts only.
    pub(crate) fn booking_classes(
        &self,
        db: &rusqlite::Connection,
    ) -> Result<BookingClasses, CoreError> {
        if let Some(classes) = self.cached_booking_classes(db) {
            return Ok(classes);
        }
        let stamp = self.data_stamp(db);
        let finisher = self.booking_finisher(db)?;
        let f = self.filter_sql(db, &BookingFilter::default())?;
        let sql = format!(
            "{}SELECT {} {BOOKING_FROM_SQL} WHERE {}",
            f.cte,
            booking_columns(&f.share_sql),
            f.where_sql
        );
        let mut stmt = db.prepare(&sql)?;
        let rows = stmt.query_map(
            params_from_iter(f.args.iter().map(|b| b.as_ref())),
            booking_from_row,
        )?;
        // Thousands of bookings share a few hundred merchants: one key and name each.
        let mut shared: HashSet<Arc<str>> = HashSet::new();
        let mut intern = |s: String| -> Arc<str> {
            shared.get(s.as_str()).cloned().unwrap_or_else(|| {
                let s: Arc<str> = s.into();
                shared.insert(s.clone());
                s
            })
        };
        let split = Self::split_parts(db, &f)?;
        let mut classes = HashMap::new();
        for row in rows {
            let (_, mut t) = row?;
            let parts = split.get(&t.id).map_or_else(Default::default, |parts| {
                parts
                    .iter()
                    .map(|p| {
                        let flow = finisher.part_flow(&t, p);
                        (p.uuid.as_str().into(), flow, p.amount_cents)
                    })
                    .collect()
            });
            finisher.finish(&mut t, None);
            let name = intern(t.merchant.name.to_lowercase());
            let merchant = intern(t.merchant.key);
            classes.insert(
                t.id,
                BookingClass {
                    flow: t.flow,
                    merchant,
                    name,
                    parts,
                },
            );
        }
        let classes = Arc::new(classes);
        self.list_cache
            .keep(db, stamp, |s| s.classes = Some(classes.clone()));
        Ok(classes)
    }

    /// The bookings whose shown merchant name contains `term` (a JSON id array), or
    /// `None` when no own or bundled merchant name in use contains it. The other names
    /// come from the counterparty or the purpose, which the text search covers, so a
    /// search for anything else never builds the booking classes.
    fn shown_merchant_ids(
        &self,
        db: &rusqlite::Connection,
        merchants: &MerchantRules,
        term: &str,
    ) -> Result<Option<String>, CoreError> {
        let term = term.to_lowercase();
        if !merchants.names_contain(&term) {
            return Ok(None);
        }
        let ids: Vec<i64> = self
            .booking_classes(db)?
            .iter()
            .filter(|(_, c)| c.name.contains(term.as_str()))
            .map(|(id, _)| *id)
            .collect();
        Ok(Some(format!("[{}]", sql_int_list(&ids))))
    }

    /// `booking_classes` if no write happened since they were built. For callers
    /// that only use them to skip work: building them finishes every booking.
    pub(crate) fn cached_booking_classes(
        &self,
        db: &rusqlite::Connection,
    ) -> Option<BookingClasses> {
        self.list_cache.at(self.data_stamp(db)).classes.clone()
    }

    /// `list_transactions`; `with_rows: false` returns the sums and counts without rows
    /// (`selection_flow`). The sums come from `booking_classes` and an id/amount query,
    /// and only the returned page is read in full and enriched.
    pub(crate) fn list_page(
        &self,
        filter: BookingFilter,
        with_rows: bool,
    ) -> Result<BookingPage, CoreError> {
        let db = self.db()?;
        // Exports and other (almost) unlimited lists read every row anyway.
        let big_page = with_rows && (filter.limit == 0 || filter.limit > 5_000);
        let cached = if !big_page {
            self.list_page_cached(&db, &filter, with_rows)?
        } else {
            None
        };
        let mut page = match cached {
            Some(page) => page,
            None => self.list_page_full(&db, &filter)?,
        };
        // same lock as the page: a sync in between cannot shift the balances (#577)
        if filter.with_balances {
            (page.running_balances, page.day_balances) =
                super::balances::page_balances(&db, &filter.account_ids, &page.transactions)?;
        }
        Ok(page)
    }

    /// The light path of `list_page`; `None` when the full one has to answer (a booking the
    /// class cache does not know).
    fn list_page_cached(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
        with_rows: bool,
    ) -> Result<Option<BookingPage>, CoreError> {
        let classes = self.booking_classes(db)?;
        let f = self.filter_sql(db, filter)?;
        let (cte, where_sql, share_sql) = (&f.cte, &f.where_sql, &f.share_sql);
        let order = if with_rows {
            " ORDER BY t.booking_date DESC, t.id DESC"
        } else {
            ""
        };
        let sql = format!(
            "{cte}SELECT t.id, t.booking_date, t.account_id, {share_sql}, t.currency {BOOKING_FROM_SQL} WHERE {where_sql}{order}"
        );
        let mut stmt = db.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(f.args.iter().map(|b| b.as_ref())), |r| {
            // the date only cuts the page: counts and sums skip the String
            let date = if with_rows { r.get(1)? } else { String::new() };
            Ok((
                r.get::<_, i64>(0)?,
                date,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, String>(4)?,
            ))
        })?;
        // the parts' shares: from the class cache, or under a category filter or netted
        // refunds from SQL
        let split = if f.parts_as_stored {
            HashMap::new()
        } else {
            Self::split_parts(db, &f)?
        };
        let mut sums = PageSums::default();
        let mut kept: Vec<(i64, String)> = Vec::new();
        // split bookings of which only some parts pass (`Booking::shown_cents`)
        let mut shown: HashMap<i64, i64> = HashMap::new();
        let mut total = 0u32;
        let totals = totals_set(db, filter)?;
        for row in rows {
            let (id, date, account_id, share, currency) = row?;
            let Some(class) = classes.get(&id) else {
                return Ok(None);
            };
            // Sums skip other currencies unless one account is selected (#1049),
            // and only accounts of the totals set (#337) contribute to the sums;
            // counts and rows stay complete either way.
            let counts = totals.as_ref().is_none_or(|set| set.contains(&account_id))
                && crate::planning::counts_in_sums(filter.account_ids.len(), &currency);
            if class.parts.is_empty() {
                if !keeps(filter, class.flow, &class.merchant) {
                    continue;
                }
                if counts {
                    sums.add(class.flow, share);
                }
            } else {
                // a split booking: each part with its own flow, kept when one part passes
                let ours = (!f.parts_as_stored)
                    .then(|| split.get(&id).map(Vec::as_slice).unwrap_or_default());
                let Some(parts) = class.part_shares(ours) else {
                    return Ok(None);
                };
                let (mut kept_parts, mut kept_cents) = (0, 0);
                for (flow, share) in parts {
                    if keeps(filter, flow, &class.merchant) {
                        kept_parts += 1;
                        kept_cents += share;
                        if counts {
                            sums.add(flow, share);
                        }
                    }
                }
                if kept_parts == 0 {
                    continue;
                }
                if with_rows && kept_parts < class.parts.len() {
                    shown.insert(id, kept_cents);
                }
            }
            total += 1;
            if with_rows {
                kept.push((id, date));
            }
        }
        let mut txs: Vec<Booking> = Vec::new();
        if with_rows {
            let limit = if filter.limit == 0 {
                usize::MAX
            } else {
                filter.limit as usize
            };
            let start = (filter.offset as usize).min(kept.len());
            let mut end = start.saturating_add(limit).min(kept.len());
            if filter.whole_days && end > start {
                // sorted by day: the rest of the page's last day follows directly
                while end < kept.len() && kept[end].1 == kept[end - 1].1 {
                    end += 1;
                }
            }
            let page_ids: Vec<i64> = kept[start..end].iter().map(|(id, _)| *id).collect();
            if !page_ids.is_empty() {
                let FilterSql {
                    cte,
                    mut where_sql,
                    mut args,
                    share_sql,
                    ..
                } = f;
                // One JSON parameter instead of one per id: no variable limit to hit.
                let json = format!(
                    "[{}]",
                    page_ids
                        .iter()
                        .map(i64::to_string)
                        .collect::<Vec<_>>()
                        .join(",")
                );
                args.push(Box::new(json));
                where_sql.push_str(&format!(
                    " AND t.id IN (SELECT value FROM json_each(?{}))",
                    args.len()
                ));
                txs = self.finished_bookings(
                    db,
                    &booking_select(&cte, &where_sql, &share_sql),
                    params_from_iter(args.iter().map(|b| b.as_ref())),
                    None,
                )?;
                for t in &mut txs {
                    // parts of both signs can add up to the whole amount: then nothing to show
                    t.shown_cents = shown.get(&t.id).copied().filter(|c| *c != t.amount_cents);
                }
            }
        }
        Ok(Some(sums.page(txs, total)))
    }

    /// Every row of the filter read and enriched; the reference the light path must match.
    fn list_page_full(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<BookingPage, CoreError> {
        let start = filter.offset as usize;
        let end = match filter.limit {
            0 => usize::MAX,
            limit => start.saturating_add(limit as usize),
        };
        let mut sums = PageSums::default();
        let mut txs: Vec<Booking> = Vec::new();
        let mut total = 0usize;
        let totals = totals_set(db, filter)?;
        self.visit_bookings(db, filter, |parts, mut t| {
            // `parts`: the booking's flow and share (the full amount, or with a category
            // filter only the split parts of that category), or each kept part of a split
            // booking (#1662). Only accounts of the totals set (#337) contribute to the
            // sums — the booking itself always stays in the list and in the counts — and
            // sums skip other currencies unless one account is selected (#1049); the rows
            // stay.
            let counts_for_totals = totals
                .as_ref()
                .is_none_or(|set| set.contains(&t.account_id));
            if counts_for_totals
                && crate::planning::counts_in_sums(filter.account_ids.len(), &t.currency)
            {
                for &(flow, share) in parts {
                    sums.add(flow, share);
                }
            }
            // Only the page is kept. `whole_days` adds the rest of its last day:
            // sorted by day, it follows directly.
            let in_page = (start..end).contains(&total)
                || (filter.whole_days
                    && txs.last().is_some_and(|l| l.booking_date == t.booking_date));
            if in_page {
                if parts.len() < t.split_count as usize {
                    let cents: i64 = parts.iter().map(|(_, share)| share).sum();
                    t.shown_cents = (cents != t.amount_cents).then_some(cents);
                }
                txs.push(t);
            }
            total += 1;
        })?;
        // only the returned page carries its tags
        attach_tags(db, &mut txs)?;
        attach_split_categories(db, &mut txs)?;
        Ok(sums.page(txs, total as u32))
    }
}

/// The effective total set behind `BookingFilter.respect_in_total` (#337):
/// `None` for a proof context (the default). An explicit `account_ids`
/// selection narrows the set — an empty result means "none" (zero sums),
/// never "all accounts".
fn totals_set(
    db: &rusqlite::Connection,
    filter: &BookingFilter,
) -> Result<Option<std::collections::HashSet<i64>>, CoreError> {
    if !filter.respect_in_total {
        return Ok(None);
    }
    let allowed = crate::user_groups::total_account_ids(db)?;
    if filter.account_ids.is_empty() {
        return Ok(Some(allowed));
    }
    let want: std::collections::HashSet<i64> = filter.account_ids.iter().copied().collect();
    Ok(Some(allowed.intersection(&want).copied().collect()))
}

#[uniffi::export]
impl Vault {
    /// Manual categorisation (wins over rules). `None` = uncategorised. A split booking gets
    /// no category of its own (#1662): its parts carry them, so this is refused; the apps ask
    /// and call `replace_split_with_category`.
    pub fn set_transaction_category(
        &self,
        transaction_id: i64,
        category_id: Option<i64>,
    ) -> Result<(), CoreError> {
        let db = self.db()?;
        if category_id.is_some() {
            let split: bool = db.query_row(
                "SELECT EXISTS(SELECT 1 FROM transaction_splits WHERE transaction_id = ?1)",
                [transaction_id],
                |r| r.get(0),
            )?;
            if split {
                return Err(CoreError::invalid(tr(
                    "Die Buchung ist aufgeteilt; ihre Teile haben eigene Kategorien. Entfernen Sie die Aufteilung, um ihr eine Kategorie zu geben.",
                )));
            }
        }
        write_manual_category(&db, transaction_id, category_id)
    }

    /// Booking day of one booking ("2026-11-09"); `None` if it does not exist.
    /// Lets the list load far enough back to show a booking it is asked to reveal.
    pub fn booking_date(&self, booking_id: i64) -> Result<Option<String>, CoreError> {
        let db = self.db()?;
        let mut stmt = db.prepare("SELECT booking_date FROM transactions WHERE id = ?1")?;
        let mut rows = stmt.query_map([booking_id], |r| r.get::<_, String>(0))?;
        Ok(rows.next().transpose()?)
    }

    /// Distinct counterparty names of all bookings, most recent first, at most
    /// `limit` (bug report #301: a log line naming a payee is scrubbed of it,
    /// whatever the list currently shows).
    pub fn counterparty_names(&self, limit: u32) -> Result<Vec<String>, CoreError> {
        let db = self.db()?;
        let mut stmt = db.prepare(
            "SELECT counterparty FROM transactions
              WHERE deleted_ms IS NULL AND counterparty <> ''
              GROUP BY counterparty ORDER BY MAX(booking_date) DESC LIMIT ?1",
        )?;
        let names = stmt
            .query_map([limit], |r| r.get::<_, String>(0))?
            .collect::<Result<Vec<_>, _>>()?;
        Ok(names)
    }

    pub fn set_transaction_checked(
        &self,
        transaction_id: i64,
        checked: bool,
    ) -> Result<(), CoreError> {
        self.db()?.execute(
            "UPDATE transactions SET checked = ?1, checked_ms = ?3 WHERE id = ?2",
            params![checked as i64, transaction_id, crate::dates::now_ms()],
        )?;
        Ok(())
    }

    /// Manual text correction of a booking's counterparty / purpose.
    pub fn update_transaction_text(
        &self,
        transaction_id: i64,
        counterparty: String,
        purpose: String,
    ) -> Result<(), CoreError> {
        let n = self.db()?.execute(
            "UPDATE transactions SET counterparty = ?1, purpose = ?2, text_ms = ?4 WHERE id = ?3",
            params![
                counterparty.trim(),
                purpose.trim(),
                transaction_id,
                crate::dates::now_ms()
            ],
        )?;
        if n == 0 {
            return Err(CoreError::NotFound {
                what: trf("Buchung {0}", &[&transaction_id]),
            });
        }
        Ok(())
    }

    /// Free-text user note of a booking (empty clears it).
    pub fn update_transaction_note(
        &self,
        transaction_id: i64,
        note: String,
    ) -> Result<(), CoreError> {
        let n = self.db()?.execute(
            "UPDATE transactions SET note = ?1, note_ms = ?3 WHERE id = ?2",
            params![note.trim(), transaction_id, crate::dates::now_ms()],
        )?;
        if n == 0 {
            return Err(CoreError::NotFound {
                what: trf("Buchung {0}", &[&transaction_id]),
            });
        }
        Ok(())
    }

    /// CSV source in list order, optionally restricted to marked bookings.
    /// The export direction intersects the list filter. Paging is ignored, and balances
    /// are only supplied when the filter describes whole bookings.
    #[uniffi::method(default(booking_ids = None, direction = None))]
    pub fn list_csv_bookings(
        &self,
        mut filter: BookingFilter,
        booking_ids: Option<Vec<i64>>,
        direction: Option<BookingDirection>,
    ) -> Result<CsvBookings, CoreError> {
        let parts_filtered = filter.category_id.is_some()
            || filter.uncategorized_only
            || filter.scope != BookingScope::All;
        let mut source = CsvBookings {
            bookings: Vec::new(),
            running_balances: Vec::new(),
            parts_filtered,
        };
        let ids = booking_ids.as_deref();
        if ids.is_some_and(<[i64]>::is_empty) {
            return Ok(source);
        }
        if let Some(direction) = direction.filter(|&d| d != BookingDirection::All) {
            if filter.direction != BookingDirection::All && filter.direction != direction {
                return Ok(source);
            }
            filter.direction = direction;
        }
        let db = self.db()?;
        let mut sql = self.filter_sql(&db, &filter)?;
        if let Some(ids) = ids {
            let ids = sql_int_list(ids);
            sql.where_sql.push_str(&format!(" AND t.id IN ({ids})"));
            // Drive the split query from the same IDs on its first (CROSS JOIN) table.
            sql.part_condition
                .push_str(&format!(" AND sp.transaction_id IN ({ids})"));
        }
        let mut matching = parts_filtered.then(HashSet::new);
        self.visit_bookings_matching(&db, &filter, &sql, matching.as_mut(), |_, booking| {
            source.bookings.push(booking);
        })?;
        attach_tags(&db, &mut source.bookings)?;
        attach_matching_split_parts(&db, &mut source.bookings, matching.as_ref())?;
        if parts_filtered {
            source
                .bookings
                .retain(|booking| booking.split_count == 0 || !booking.parts.is_empty());
        }
        if filter.with_balances && !parts_filtered {
            source.running_balances =
                super::balances::page_balances(&db, &filter.account_ids, &source.bookings)?.0;
        }
        Ok(source)
    }
    /// Exports all bookings matching `filter` (its paging is ignored) as UTF-8 CSV
    /// with BOM, semicolon-separated, for Excel.
    pub fn export_bookings_csv(&self, mut filter: BookingFilter) -> Result<String, CoreError> {
        use crate::export::{ExportCsvRow, csv_amount, csv_field, csv_text};

        filter.with_balances = false;
        let mut out = String::from(
            "\u{FEFF}Datum;Konto;Name;IBAN;Verwendungszweck;Kategorie;Betrag;Währung;Tags\r\n",
        );
        for booking in self.list_csv_bookings(filter, None, None)?.bookings {
            ExportCsvRow::from(booking).write_lines(|r| {
                let row = [
                    csv_field(&r.date),
                    csv_text(&r.account_name),
                    csv_text(&r.counterparty),
                    csv_text(&r.counterparty_iban),
                    csv_text(&r.purpose),
                    csv_text(&r.category),
                    csv_amount(r.amount_cents),
                    csv_text(&r.currency),
                    csv_text(&r.tags),
                ];
                out.push_str(&row.join(";"));
                out.push_str("\r\n");
            });
        }
        Ok(out)
    }
}

#[cfg(test)]
mod paging_tests {
    use super::*;
    use std::sync::Arc;

    fn demo() -> (Arc<Vault>, std::path::PathBuf) {
        let p = crate::test_support::thread_temp_path("page.db");
        let v = Vault::open(p.to_string_lossy().to_string(), vec![7u8; 32]).unwrap();
        v.seed_demo_data().unwrap();
        (v, p)
    }

    #[test]
    fn counterparty_names_are_distinct_newest_first_and_limited() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        let names = v.counterparty_names(1000).unwrap();
        let mut unique = names.clone();
        unique.sort();
        unique.dedup();
        assert_eq!(unique.len(), names.len(), "distinct");
        assert!(!names.iter().any(String::is_empty));
        for b in all.iter().filter(|b| !b.counterparty.is_empty()) {
            assert!(
                names.contains(&b.counterparty),
                "{} missing",
                b.counterparty
            );
        }
        let newest = all.iter().find(|b| !b.counterparty.is_empty()).unwrap();
        let newest_date = &newest.booking_date;
        let first = all.iter().find(|b| b.counterparty == names[0]).unwrap();
        assert_eq!(&first.booking_date, newest_date);
        assert_eq!(v.counterparty_names(3).unwrap().len(), 3);
        let _ = std::fs::remove_file(p);
    }

    fn debug(bookings: &[Booking]) -> Vec<String> {
        bookings.iter().map(|b| format!("{b:?}")).collect()
    }

    #[test]
    fn a_page_is_a_slice_of_the_full_list() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let page = |offset, whole_days| {
            v.list_transactions(BookingFilter {
                limit: 5,
                offset,
                whole_days,
                ..Default::default()
            })
            .unwrap()
        };
        let third = page(3, false);
        assert_eq!(debug(&third.transactions), debug(&all.transactions[3..8]));
        assert_eq!(third.total_count, all.total_count);
        assert_eq!(third.income_cents, all.income_cents);
        assert_eq!(third.expense_cents, all.expense_cents);
        assert!(page(all.total_count + 1, true).transactions.is_empty());
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn bookings_by_ids_read_like_the_list_newest_first() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let picked: Vec<Booking> = all.transactions.iter().step_by(3).cloned().collect();
        let ids: Vec<i64> = picked.iter().rev().map(|b| b.id).collect();
        let by_ids = v.bookings_by_ids(&v.db().unwrap(), &ids).unwrap();
        assert_eq!(debug(&by_ids), debug(&picked));
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn selection_flow_sums_like_the_list() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let flow = v.selection_flow(vec![], None, None).unwrap();
        assert_eq!(format!("{flow:?}"), format!("{:?}", all.flow));
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn whole_day_pages_never_split_a_day_and_add_up() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        assert!(all.len() > 40);
        let mut loaded: Vec<Booking> = Vec::new();
        let mut pages = 0;
        while loaded.len() < all.len() {
            let page = v
                .list_transactions(BookingFilter {
                    limit: 7,
                    offset: loaded.len() as u32,
                    whole_days: true,
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(page.total_count as usize, all.len());
            assert!(
                page.transactions.len() >= 7 || loaded.len() + page.transactions.len() == all.len()
            );
            loaded.extend(page.transactions);
            // the next booking, if any, belongs to another day
            if let Some(next) = all.get(loaded.len()) {
                assert_ne!(next.booking_date, loaded.last().unwrap().booking_date);
            }
            pages += 1;
            assert!(pages < 1000);
        }
        let ids = |l: &[Booking]| l.iter().map(|b| b.id).collect::<Vec<_>>();
        assert_eq!(ids(&loaded), ids(&all));
        // without the flag the limit is exact
        let exact = v
            .list_transactions(BookingFilter {
                limit: 7,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(exact.transactions.len(), 7);
        // an offset behind the end is an empty page, not an error
        let past = v
            .list_transactions(BookingFilter {
                limit: 7,
                offset: all.len() as u32 + 5,
                whole_days: true,
                ..Default::default()
            })
            .unwrap();
        assert!(past.transactions.is_empty());
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn amount_range_filters_by_absolute_amount() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        let (min, max) = (5_000, 20_000);
        let range = |lo, hi| BookingFilter {
            amount_min_cents: lo,
            amount_max_cents: hi,
            ..Default::default()
        };
        let expected = |keep: &dyn Fn(i64) -> bool| {
            all.iter().filter(|b| keep(b.amount_cents.abs())).count() as u32
        };
        let both = v.list_transactions(range(Some(min), Some(max))).unwrap();
        assert!(both.total_count > 0, "the demo vault has bookings in range");
        assert_eq!(both.total_count, expected(&|a| (min..=max).contains(&a)));
        assert!(
            both.transactions
                .iter()
                .all(|b| (min..=max).contains(&b.amount_cents.abs()))
        );
        // the sign is ignored: income and expenses both count
        assert!(both.transactions.iter().any(|b| b.amount_cents > 0));
        assert!(both.transactions.iter().any(|b| b.amount_cents < 0));
        // one-sided ranges
        assert_eq!(
            v.count_transactions(range(Some(min), None)).unwrap(),
            expected(&|a| a >= min)
        );
        assert_eq!(
            v.count_transactions(range(None, Some(max))).unwrap(),
            expected(&|a| a <= max)
        );
        // together with the direction filter
        let expenses = v
            .count_transactions(BookingFilter {
                direction: BookingDirection::Expense,
                ..range(Some(min), Some(max))
            })
            .unwrap();
        let expected_expenses = all
            .iter()
            .filter(|b| b.amount_cents < 0 && (min..=max).contains(&b.amount_cents.abs()))
            .count() as u32;
        assert_eq!(expenses, expected_expenses);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn count_matches_the_list_total() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        let some = &all[all.len() / 2];
        let filters = [
            BookingFilter::default(),
            BookingFilter {
                checked: Some(false),
                ..Default::default()
            },
            BookingFilter {
                date_from: Some(some.booking_date.clone()),
                direction: BookingDirection::Expense,
                limit: 3,
                ..Default::default()
            },
            BookingFilter {
                account_ids: vec![some.account_id],
                search: Some(some.counterparty.clone()),
                ..Default::default()
            },
            BookingFilter {
                category_id: all.iter().find_map(|b| b.category_id),
                include_subcategories: true,
                ..Default::default()
            },
            BookingFilter {
                uncategorized_only: true,
                ..Default::default()
            },
            BookingFilter {
                scope: BookingScope::Investments,
                ..Default::default()
            },
            BookingFilter {
                merchant_key: Some(some.merchant.key.clone()),
                ..Default::default()
            },
        ];
        for f in filters {
            let listed = v.list_transactions(f.clone()).unwrap().total_count;
            assert_eq!(v.count_transactions(f.clone()).unwrap(), listed, "{f:?}");
        }
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn mark_all_checked_by_filter_and_undo() {
        let (v, p) = demo();
        let unchecked = BookingFilter {
            checked: Some(false),
            ..Default::default()
        };
        let before = v.list_transactions(unchecked.clone()).unwrap().total_count;
        assert!(before > 1);
        let ids = v.set_checked_for_filter(unchecked.clone(), true).unwrap();
        assert_eq!(ids.len() as u32, before);
        assert_eq!(
            v.list_transactions(unchecked.clone()).unwrap().total_count,
            0
        );
        // a second run changes nothing
        assert!(
            v.set_checked_for_filter(unchecked.clone(), true)
                .unwrap()
                .is_empty()
        );
        // undo restores exactly the touched bookings
        v.set_checked_for_ids(ids, false).unwrap();
        assert_eq!(v.list_transactions(unchecked).unwrap().total_count, before);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn mark_all_checked_respects_search_category_and_period() {
        let (v, p) = demo();
        v.set_checked_for_filter(BookingFilter::default(), false)
            .unwrap();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let cat = all.transactions.iter().find_map(|b| b.category_id).unwrap();
        let mid = all.transactions[all.transactions.len() / 2]
            .booking_date
            .clone();
        let filters = [
            BookingFilter {
                search: Some("rewe".into()),
                ..Default::default()
            },
            BookingFilter {
                category_id: Some(cat),
                include_subcategories: true,
                ..Default::default()
            },
            BookingFilter {
                date_from: Some(mid.clone()),
                direction: BookingDirection::Expense,
                ..Default::default()
            },
        ];
        for f in filters {
            v.set_checked_for_filter(BookingFilter::default(), false)
                .unwrap();
            let shown = v
                .list_transactions(BookingFilter {
                    checked: Some(false),
                    ..f.clone()
                })
                .unwrap()
                .total_count;
            assert!(
                shown > 0 && shown < all.total_count,
                "filter must narrow: {shown}"
            );
            let ids = v
                .set_checked_for_filter(
                    BookingFilter {
                        checked: Some(false),
                        ..f
                    },
                    true,
                )
                .unwrap();
            assert_eq!(ids.len() as u32, shown);
            let left = v
                .list_transactions(BookingFilter {
                    checked: Some(false),
                    ..Default::default()
                })
                .unwrap()
                .total_count;
            assert_eq!(left, all.total_count - shown);
        }
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn mark_all_checked_respects_scope() {
        let (v, p) = demo();
        // start with everything new
        v.set_checked_for_filter(BookingFilter::default(), false)
            .unwrap();
        let count = |scope: BookingScope| {
            v.list_transactions(BookingFilter {
                checked: Some(false),
                scope,
                ..Default::default()
            })
            .unwrap()
            .total_count
        };
        let (all, everyday) = (count(BookingScope::All), count(BookingScope::Everyday));
        assert!(everyday < all, "demo has investments");
        let ids = v
            .set_checked_for_filter(
                BookingFilter {
                    checked: Some(false),
                    scope: BookingScope::Everyday,
                    ..Default::default()
                },
                true,
            )
            .unwrap();
        assert_eq!(ids.len() as u32, everyday);
        // what is outside the scope stays new
        assert_eq!(count(BookingScope::All), all - everyday);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn uncategorized_leaves_out_detected_own_transfers() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let open: Vec<_> = all
            .transactions
            .iter()
            .filter(|b| {
                b.category_id.is_none() && b.split_count == 0 && b.flow != FlowKind::Transfer
            })
            .collect();
        let unc = BookingFilter {
            uncategorized_only: true,
            ..Default::default()
        };
        let page = v.list_transactions(unc.clone()).unwrap();
        assert!(
            page.transactions
                .iter()
                .all(|b| b.flow != FlowKind::Transfer)
        );
        assert_eq!(page.total_count as usize, open.len());
        assert_eq!(
            v.count_transactions(unc.clone()).unwrap() as usize,
            open.len()
        );
        // "mark all as checked" touches exactly the listed bookings, never the hidden transfers
        let made_transfer = open
            .iter()
            .find(|b| !b.checked && b.flow == FlowKind::Consumption)
            .unwrap()
            .id;
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = 'DE89370400440532013000' WHERE id = ?1",
                [made_transfer],
            )
            .unwrap();
        assert_eq!(
            v.count_transactions(unc.clone()).unwrap() as usize,
            open.len() - 1
        );
        let mut changed = v.set_checked_for_filter(unc, true).unwrap();
        changed.sort_unstable();
        let mut listed: Vec<i64> = open
            .iter()
            .filter(|b| !b.checked && b.id != made_transfer)
            .map(|b| b.id)
            .collect();
        listed.sort_unstable();
        assert_eq!(changed, listed);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn search_finds_spaced_iban_and_own_account_number() {
        let (v, p) = demo();
        let accounts = v.list_accounts().unwrap();
        let giro = accounts
            .iter()
            .find(|a| a.iban == "DE89370400440532013000")
            .expect("demo giro");
        let spaced = "DE89 3704 0044 0532 0130 00";
        let by_iban = v
            .list_transactions(BookingFilter {
                search: Some(spaced.into()),
                ..Default::default()
            })
            .unwrap();
        assert!(
            by_iban.total_count > 0,
            "spaced IBAN should match the own account"
        );
        assert!(
            by_iban.transactions.iter().all(|b| b.account_id == giro.id),
            "hits must belong to the IBAN's account"
        );
        let by_number = v
            .list_transactions(BookingFilter {
                search: Some("0532 0130 00".into()),
                ..Default::default()
            })
            .unwrap();
        assert!(by_number.total_count > 0);
        assert!(
            by_number
                .transactions
                .iter()
                .all(|b| b.account_id == giro.id)
        );
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn search_finds_the_note() {
        let (v, p) = demo();
        let search = |q: &str| {
            v.list_transactions(BookingFilter {
                search: Some(q.into()),
                ..Default::default()
            })
            .unwrap()
        };
        assert_eq!(search("Zebrapinguin").total_count, 0);
        let b = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions[0]
            .clone();
        v.update_transaction_note(b.id, "Zebrapinguin für Anna".into())
            .unwrap();
        let hits = search("zebrapinguin");
        assert_eq!(hits.total_count, 1);
        assert_eq!(hits.transactions[0].id, b.id);
        // several terms must all match, each in any field: note + counterparty
        let both = search(&format!(
            "Anna {}",
            b.counterparty.split_whitespace().next().unwrap()
        ));
        assert!(both.transactions.iter().any(|t| t.id == b.id));
        assert_eq!(search("Anna Nirgendwo").total_count, 0);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn checked_filter_selects_new_or_checked_bookings() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        let first = all.first().unwrap();
        assert_eq!(
            v.booking_date(first.id).unwrap().as_deref(),
            Some(first.booking_date.as_str())
        );
        assert_eq!(v.booking_date(-1).unwrap(), None);
        let pick = all.iter().find(|b| !b.checked).expect("a new booking").id;
        v.set_transaction_checked(pick, true).unwrap();
        let of = |checked: Option<bool>| {
            v.list_transactions(BookingFilter {
                checked,
                ..Default::default()
            })
            .unwrap()
        };
        let (new, done) = (of(Some(false)), of(Some(true)));
        assert!(new.transactions.iter().all(|b| !b.checked));
        assert!(done.transactions.iter().all(|b| b.checked));
        assert!(done.transactions.iter().any(|b| b.id == pick));
        assert_eq!(
            new.total_count + done.total_count,
            of(None).total_count,
            "the count follows the filter"
        );
        let _ = std::fs::remove_file(p);
    }
}

#[cfg(test)]
mod own_transfer_tests {
    use super::*;
    use crate::test_support::TempDir;
    use rusqlite::params;
    use std::sync::Arc;

    const GIRO_IBAN: &str = "DE89370400440532013000";
    const KIND_IBAN: &str = "DE02120300000000202051";

    /// Two own accounts (parent Giro, child account) and one booking per case on
    /// the child account, all coming from the parent's IBAN.
    fn vault_with(cases: &[(&str, i64, &str, Option<&str>)]) -> (TempDir, Arc<Vault>, Vec<i64>) {
        let dir = TempDir::new("own-transfer");
        let v = Vault::open(dir.join("v.db").to_string_lossy().into(), vec![7u8; 32]).unwrap();
        let db = v.db().unwrap();
        db.execute(
            "INSERT INTO bank_connections(connector, display_name, login_name) VALUES ('fints:12345678', 'Bank', 'me')",
            [],
        )
        .unwrap();
        let con = db.last_insert_rowid();
        db.execute("INSERT INTO account_groups(name) VALUES ('G')", [])
            .unwrap();
        let group = db.last_insert_rowid();
        let mut accounts = vec![];
        for (ext, name, iban) in [("A1", "Eltern", GIRO_IBAN), ("A2", "Kind", KIND_IBAN)] {
            db.execute(
                "INSERT INTO accounts(connection_id, group_id, external_ref, name, kind, iban) VALUES (?1, ?5, ?2, ?3, 'checking', ?4)",
                params![con, ext, name, iban, group],
            )
            .unwrap();
            accounts.push(db.last_insert_rowid());
        }
        let mut ids = vec![];
        for (i, (cp, cents, purpose, cat)) in cases.iter().enumerate() {
            let cat_id: Option<i64> = cat.map(|path| {
                let mut parent: Option<i64> = None;
                for seg in path.split('/') {
                    let found: Option<i64> = db
                        .query_row(
                            "SELECT id FROM categories WHERE name = ?1 AND parent_id IS ?2",
                            params![seg, parent],
                            |r| r.get(0),
                        )
                        .ok();
                    parent = Some(found.unwrap_or_else(|| {
                        db.execute(
                            "INSERT INTO categories(name, parent_id) VALUES (?1, ?2)",
                            params![seg, parent],
                        )
                        .unwrap();
                        db.last_insert_rowid()
                    }));
                }
                parent.unwrap()
            });
            db.execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, counterparty_iban, purpose, category_id, category_source)
                 VALUES (?1, ?2, '2024-03-05', ?3, ?4, ?5, ?6, ?7, ?8)",
                params![
                    accounts[1],
                    format!("t{i}"),
                    cents,
                    cp,
                    GIRO_IBAN,
                    purpose,
                    cat_id,
                    if cat_id.is_some() { "manual" } else { "none" }
                ],
            )
            .unwrap();
            ids.push(db.last_insert_rowid());
        }
        drop(db);
        (dir, v, ids)
    }

    fn flow_of(v: &Vault, id: i64) -> FlowKind {
        v.list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| b.id == id)
            .unwrap()
            .flow
    }

    #[test]
    fn imported_moneymoney_security_purchases_are_investments_on_read() {
        let (_dir, v, ids) = vault_with(&[
            (
                "Unbekanntes Wertpapier",
                -250_00,
                "Kauf",
                Some("Ausgaben/Sparen & Anlegen/Wertpapieranlage"),
            ),
            (
                "Supermarkt",
                -40_00,
                "Einkauf",
                Some("Ausgaben/Lebensmittel"),
            ),
            (
                "Tagesgeld",
                -75_00,
                "Sparen",
                Some("Ausgaben/Sparen & Anlegen/Tagesgeld"),
            ),
        ]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Consumption);
        assert_eq!(flow_of(&v, ids[2]), FlowKind::Consumption);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.investment_cents, -250_00);
        assert_eq!(page.consumption_cents, -115_00);
    }

    /// Review of #2218: a role chosen in GiroCrab (#931) beats the name of an imported
    /// securities category, also when it is inherited from a parent; without a choice the
    /// name still makes the purchase an investment.
    #[test]
    fn chosen_role_beats_the_securities_category_name() {
        let (_dir, v, ids) = vault_with(&[
            (
                "Unbekanntes Wertpapier",
                -250_00,
                "Kauf",
                Some("Ausgaben/Sparen & Anlegen/Wertpapieranlage"),
            ),
            (
                "Unbekanntes Wertpapier",
                300_00,
                "Verkauf",
                Some("Einnahmen/Wertpapierverkäufe"),
            ),
        ]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        let cats = v.list_categories(None, None).unwrap();
        let id_of = |name: &str| cats.iter().find(|c| c.name == name).unwrap().id;
        // a seeded role (stamp 0) is no choice: the name still decides
        v.db()
            .unwrap()
            .execute(
                "UPDATE categories SET role = 'income', role_ms = 0 WHERE id = ?1",
                [id_of("Einnahmen")],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Investment);
        v.set_category_role(id_of("Einnahmen"), Some(CategoryRole::Income))
            .unwrap();
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Income);
        v.set_category_role(id_of("Wertpapieranlage"), Some(CategoryRole::Consumption))
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Consumption);
        v.set_category_role(id_of("Wertpapieranlage"), None)
            .unwrap();
        v.set_category_role(id_of("Sparen & Anlegen"), Some(CategoryRole::Consumption))
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Consumption);
    }

    #[test]
    fn security_custom_merchant_and_fallback_logo_are_preserved() {
        use crate::merchants::{CustomSpec, MerchantSettings};

        let (_dir, v, ids) = vault_with(&[(
            "Zorvexa GmbH",
            -250_00,
            "Unknown Fund 1 Stk",
            Some("Ausgaben/Sparen & Anlegen/Wertpapieranlage"),
        )]);
        let db = v.db().unwrap();
        let raw = || {
            db.query_row(
                &format!(
                    "SELECT {} {} WHERE t.id = ?1",
                    booking_columns("0"),
                    BOOKING_FROM_SQL
                ),
                [ids[0]],
                booking_from_row,
            )
            .unwrap()
            .1
        };
        let mut booking = raw();
        let mut finisher = BookingFinisher::load(
            &db,
            MerchantRules::builtin().clone(),
            v.refund_markers(&db).unwrap(),
        )
        .unwrap();
        enrich(&mut booking, &finisher.merchants, false, None);
        assert_eq!(booking.merchant.domain_source, "company");
        finisher.finish(&mut booking, None);
        assert_eq!(booking.flow, FlowKind::Investment);
        assert_eq!(booking.merchant.name, "Unknown Fund");
        assert_eq!(booking.merchant.sf_symbol, "chart.line.uptrend.xyaxis");
        assert!(booking.merchant.domain.is_empty());
        assert!(booking.merchant.domain_candidates.is_empty());
        assert!(booking.merchant.domain_source.is_empty());
        assert!(booking.merchant_domain.is_none());

        let mut booking = raw();
        enrich(&mut booking, &finisher.merchants, false, None);
        finisher
            .overrides
            .insert(booking.merchant.key.clone(), "example.org".into());
        finisher.finish(&mut booking, None);
        assert_eq!(booking.merchant.domain, "example.org");
        assert_eq!(booking.merchant.domain_source, "override");

        let rules = MerchantRules::for_settings(MerchantSettings {
            custom: vec![CustomSpec {
                uuid: "test".into(),
                name: "My custom fund".into(),
                needles: vec!["zorvexa".into()],
                based_on: String::new(),
            }],
            ..MerchantSettings::default()
        });
        let finisher = BookingFinisher::load(&db, rules, v.refund_markers(&db).unwrap()).unwrap();
        let mut booking = raw();
        finisher.finish(&mut booking, None);
        assert_eq!(booking.flow, FlowKind::Investment);
        assert_eq!(booking.merchant.key, "u:test");
        assert_eq!(booking.merchant.name, "My custom fund");
        assert_eq!(booking.merchant_name, "My custom fund");
    }

    #[test]
    fn imported_security_sales_reduce_net_investment() {
        let (_dir, v, ids) = vault_with(&[
            (
                "Unbekanntes Wertpapier",
                -250_00,
                "Kauf",
                Some("Ausgaben/Sparen & Investieren/ETF-SPARPLÄNE"),
            ),
            (
                "Unbekanntes Wertpapier",
                100_00,
                "Verkauf",
                Some("Einnahmen/Sparen & Investieren/Wertpapierverkäufe"),
            ),
            ("Depot", 20_00, "Dividende", Some("Einnahmen/Dividenden")),
            ("Bank", 5_00, "Zinsen", Some("Einnahmen/Zinsen")),
        ]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Investment);
        assert_eq!(flow_of(&v, ids[2]), FlowKind::Income);
        assert_eq!(flow_of(&v, ids[3]), FlowKind::Income);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.investment_cents, -150_00);
        assert_eq!(page.income_cents, 25_00);
        assert_eq!(page.consumption_cents, 0);
        assert_eq!(page.flow.invested_cents, 150_00);
        assert_eq!(
            v.selection_flow(vec![], None, None).unwrap().invested_cents,
            150_00
        );
    }

    #[test]
    fn uncategorised_booking_between_own_accounts_is_a_transfer() {
        let (_d, v, ids) = vault_with(&[("Papa", 500_00, "Taschengeld", None)]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 0);
        assert_eq!(page.flow.income_cents, 0);
    }

    #[test]
    fn explicit_non_transfer_category_keeps_its_flow() {
        let (_d, v, ids) =
            vault_with(&[("Papa", 500_00, "Taschengeld", Some("Sonstige Einnahmen"))]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Income);
        let f = v.selection_flow(vec![], None, None).unwrap();
        assert_eq!(f.income_cents, 500_00);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 500_00);
    }

    /// Issue #94 follow-up (NiTRoeSE, 2026-11-15): MoneyMoney types internal
    /// transfers "Umbuchung" (`unformatted_type` → booking text, comdirect
    /// "Übertrag / Überweisung"). An explicit non-transfer category must keep
    /// its flow despite that wording — otherwise the categorised credits on a
    /// child's account silently drop out of the Einnahmen KPI.
    #[test]
    fn explicit_category_beats_umbuchung_booking_text() {
        let (_d, v, ids) = vault_with(&[
            ("Mama", 500_00, "Taschengeld", Some("Einnahmen/Sonstiges")),
            ("Papa", -40_00, "Miete", Some("Wohnen")),
        ]);
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET booking_text = CASE WHEN amount_cents > 0 \
                 THEN 'Umbuchung' ELSE 'Übertrag / Überweisung' END",
                [],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Income);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Consumption);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 500_00);
        assert_eq!(page.expense_cents, -40_00);
    }

    /// Without an explicit category the transfer wording of the booking text
    /// still decides (comdirect books incoming transfers "Übertrag /
    /// Überweisung") — the rescue above must not weaken that heuristic.
    #[test]
    fn uncategorised_transfer_wording_stays_a_transfer() {
        let (_d, v, ids) = vault_with(&[("Mama", 500_00, "Taschengeld", None)]);
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET booking_text = 'Übertrag / Überweisung', \
                 counterparty_iban = 'DE75512108001245126199'",
                [],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 0);
    }

    #[test]
    fn expense_with_category_to_own_account_counts_as_consumption() {
        let (_d, v, ids) = vault_with(&[("Papa", -40_00, "Kino", Some("Freizeit"))]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Consumption);
        assert_eq!(
            v.selection_flow(vec![], None, None)
                .unwrap()
                .consumption_cents,
            40_00
        );
    }

    #[test]
    fn investment_to_own_account_keeps_investment_flow() {
        let (_d, v, ids) = vault_with(&[
            ("Depot", -100_00, "Sparplan MSCI World", None),
            (
                "Depot",
                -100_00,
                "Sparplan MSCI World",
                Some("Sparen & Investieren"),
            ),
        ]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Investment);
        assert_eq!(
            v.selection_flow(vec![], None, None).unwrap().invested_cents,
            200_00
        );
    }

    #[test]
    fn categories_in_scope_lists_only_the_categories_of_that_filter() {
        let (_d, v, ids) = vault_with(&[
            (
                "Depot",
                -100_00,
                "Sparplan MSCI World",
                Some("Anlage/Sparplan"),
            ),
            ("Kino", -40_00, "Film", Some("Freizeit")),
            ("Mama", 20_00, "Geschenk", None),
        ]);
        let cat = |i: usize| {
            v.list_transactions(BookingFilter::default())
                .unwrap()
                .transactions
                .into_iter()
                .find(|t| t.id == ids[i])
                .unwrap()
                .category_id
        };
        let (savings, leisure) = (cat(0).unwrap(), cat(1).unwrap());
        assert_eq!(
            v.categories_in_scope(BookingScope::Investments).unwrap(),
            vec![savings]
        );
        assert_eq!(
            v.categories_in_scope(BookingScope::Everyday).unwrap(),
            vec![leisure]
        );
        let mut all = v.categories_in_scope(BookingScope::All).unwrap();
        all.sort();
        assert_eq!(all, vec![savings.min(leisure), savings.max(leisure)]);
    }

    #[test]
    fn categories_in_scope_counts_a_split_booking_only_by_its_parts() {
        let (_d, v, ids) = vault_with(&[
            ("Kino", -40_00, "Film", Some("Freizeit")),
            ("Markt", -30_00, "Einkauf", Some("Lebensmittel")),
        ]);
        let cat = |i: usize| {
            v.list_transactions(BookingFilter::default())
                .unwrap()
                .transactions
                .into_iter()
                .find(|t| t.id == ids[i])
                .unwrap()
                .category_id
        };
        let (leisure, groceries) = (cat(0).unwrap(), cat(1).unwrap());
        // the cinema booking is split: one part groceries, one part without category
        {
            let db = v.db().unwrap();
            for (position, (category, cents)) in [(Some(groceries), -25_00_i64), (None, -15_00)]
                .into_iter()
                .enumerate()
            {
                db.execute(
                    "INSERT INTO transaction_splits (transaction_id, category_id, amount_cents, uuid, position)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                    rusqlite::params![ids[0], category, cents, format!("part-{position}"), position as i64],
                )
                .unwrap();
            }
        }
        // its own category holds none of it, the part's category does; no part adds `None`
        assert_eq!(
            v.categories_in_scope(BookingScope::Everyday).unwrap(),
            vec![groceries]
        );
        assert!(
            !v.categories_in_scope(BookingScope::All)
                .unwrap()
                .contains(&leisure)
        );
    }

    #[test]
    fn explicit_imported_transfer_role_is_a_transfer() {
        let (_d, v, ids) = vault_with(&[
            ("Papa", 500_00, "x", Some("Umbuchung")),
            ("Papa", 500_00, "x", Some("Privat/Geldtransit")),
            // no own IBAN involved: the category role alone decides (#931)
        ]);
        for cat in v
            .list_categories(None, None)
            .unwrap()
            .into_iter()
            .filter(|c| matches!(c.name.as_str(), "Umbuchung" | "Geldtransit"))
        {
            v.set_category_role(cat.id, Some(CategoryRole::Neutral))
                .unwrap();
        }
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Transfer);
        assert_eq!(
            v.selection_flow(vec![], None, None).unwrap().income_cents,
            0
        );
    }

    #[test]
    fn custom_transfer_name_has_no_builtin_role() {
        let (_d, v, ids) = vault_with(&[("Papa", 500_00, "x", Some("Umbuchungen"))]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Income);
    }

    /// comdirect books incoming transfers as "Übertrag / Überweisung": a
    /// salary must not become a transfer by that booking text.
    #[test]
    fn salary_with_transfer_booking_text_is_income() {
        let (_d, v, ids) = vault_with(&[
            (
                "UHB Software",
                4254_94,
                "LOHN / GEHALT 10/26 EREF:",
                Some("Salary"),
            ),
            ("UHB Software", 4254_94, "LOHN / GEHALT 09/26 EREF:", None),
        ]);
        v.db()
            .unwrap()
            .execute_batch(
                "UPDATE transactions SET booking_text = 'Übertrag / Überweisung',
                     counterparty_iban = 'DE75512108001245126199'",
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Income);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Income);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 2 * 4254_94);
    }
}

/// The light path of `list_page` (class cache + id/amount query) must answer exactly like
/// the full one that enriches every row, and cached work must never outlive a write.
#[cfg(test)]
mod list_cache_tests {
    use super::*;
    use crate::test_support::TempDir;

    fn demo(name: &str) -> (Arc<Vault>, TempDir) {
        let dir = TempDir::new(name);
        let v = Vault::open(dir.join("v.db").to_string_lossy().into(), vec![7u8; 32]).unwrap();
        v.seed_demo_data().unwrap();
        (v, dir)
    }

    fn ids(bookings: &[Booking]) -> Vec<i64> {
        bookings.iter().map(|b| b.id).collect()
    }

    /// `collect_bookings` of `filter` must keep exactly what finishing every
    /// booking of the filter's SQL part and applying `keeps` keeps. The reference judges a
    /// booking by its own flow, so it holds only without split bookings (the demo vault has
    /// none); a split booking is kept by its parts (#1662), see the split tests below.
    fn visits_like_a_full_pass(v: &Vault, filter: &BookingFilter) {
        let unclassed = BookingFilter {
            scope: BookingScope::All,
            merchant_key: None,
            ..filter.clone()
        };
        let db = v.db().unwrap();
        let reference: Vec<Booking> = v
            .collect_bookings(&db, &unclassed)
            .unwrap()
            .into_iter()
            .filter(|b| keeps(filter, b.flow, &b.merchant.key))
            .collect();
        let visited = v.collect_bookings(&db, filter).unwrap();
        assert!(!visited.is_empty(), "{filter:?}");
        assert_eq!(ids(&visited), ids(&reference), "{filter:?}");
    }

    fn same(v: &Vault, filter: BookingFilter) {
        let light = v.list_transactions(filter.clone()).unwrap();
        let full = {
            let db = v.db().unwrap();
            v.list_page_full(&db, &filter).unwrap()
        };
        assert_eq!(
            v.count_transactions(filter.clone()).unwrap(),
            full.total_count,
            "{filter:?}"
        );
        assert_eq!(
            ids(&light.transactions),
            ids(&full.transactions),
            "{filter:?}"
        );
        assert_eq!(light.total_count, full.total_count, "{filter:?}");
        assert_eq!(light.income_cents, full.income_cents, "{filter:?}");
        assert_eq!(light.expense_cents, full.expense_cents, "{filter:?}");
        assert_eq!(
            light.consumption_cents, full.consumption_cents,
            "{filter:?}"
        );
        assert_eq!(light.investment_cents, full.investment_cents, "{filter:?}");
        assert_eq!(light.perk_cents, full.perk_cents, "{filter:?}");
        let flows = |p: &BookingPage| p.transactions.iter().map(|b| b.flow).collect::<Vec<_>>();
        assert_eq!(flows(&light), flows(&full), "{filter:?}");
        let shown = |p: &BookingPage| {
            p.transactions
                .iter()
                .map(|b| b.shown_cents)
                .collect::<Vec<_>>()
        };
        assert_eq!(shown(&light), shown(&full), "{filter:?}");
        let cats = |p: &BookingPage| {
            p.transactions
                .iter()
                .map(|b| b.category_path.clone())
                .collect::<Vec<_>>()
        };
        assert_eq!(cats(&light), cats(&full), "{filter:?}");
    }

    /// A new top-level category, with `role` set when given (none = it counts as spending).
    fn category(v: &Vault, name: &str, role: Option<CategoryRole>) -> i64 {
        let id = v
            .create_category(name.into(), None, String::new(), String::new())
            .unwrap();
        if role.is_some() {
            v.set_category_role(id, role).unwrap();
        }
        id
    }

    /// The newest booked EUR purchase over 10 € that counts as spending and is not split yet.
    fn purchase(v: &Vault) -> Booking {
        v.list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| {
                b.amount_cents < -1000
                    && b.flow == FlowKind::Consumption
                    && b.currency == "EUR"
                    && b.split_count == 0
                    && !b.is_pending
            })
            .unwrap()
    }

    /// Splits `b` into two halves; returns their amounts.
    fn split(v: &Vault, b: &Booking, first: i64, second: i64) -> (i64, i64) {
        let half = b.amount_cents / 2;
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id: Some(category_id),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(
            b.id,
            vec![part(first, half), part(second, b.amount_cents - half)],
        )
        .unwrap();
        (half, b.amount_cents - half)
    }

    /// The selection sums of `filter` (light path).
    fn flow_of(v: &Vault, filter: BookingFilter) -> SelectionFlow {
        v.list_page(filter, false).unwrap().flow
    }

    fn cash_out(v: &Vault) -> i64 {
        v.cashflow_by_period(crate::models::PeriodGranularity::Month, 12, None, true)
            .unwrap()
            .iter()
            .map(|p| p.expense_cents)
            .sum()
    }

    /// A page of 20: `same` then compares the light path with the full one (a list without
    /// limit takes the full path on both sides).
    fn paged(filter: BookingFilter) -> BookingFilter {
        BookingFilter {
            limit: 20,
            ..filter
        }
    }

    #[test]
    fn a_neutral_part_of_a_split_booking_is_no_spending() {
        let (v, _dir) = demo("split-neutral");
        let b = purchase(&v);
        let (own, lent) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        let all = BookingFilter::default;
        let (before, cash_before) = (flow_of(&v, all()), cash_out(&v));
        let (half, rest) = split(&v, &b, own, lent);
        // only the own half still counts, in the KPI tiles and in the cash flow
        assert_eq!(
            before.consumption_cents - flow_of(&v, all()).consumption_cents,
            -rest
        );
        assert_eq!(cash_before - cash_out(&v), -rest, "cash flow");
        // under a category filter only that category's part counts, with its own flow
        let only = |category_id| BookingFilter {
            category_id: Some(category_id),
            ..Default::default()
        };
        assert_eq!(flow_of(&v, only(lent)).consumption_cents, 0);
        assert_eq!(flow_of(&v, only(own)).consumption_cents, -half);
        same(&v, paged(all()));
        same(&v, paged(only(lent)));
        same(&v, paged(only(own)));
    }

    #[test]
    fn tag_totals_and_the_dashboard_count_the_parts_of_a_split_booking() {
        let (v, _dir) = demo("split-totals");
        let b = purchase(&v);
        let tag = v.create_tag("Geteilt".into(), String::new()).unwrap().id;
        v.set_booking_tags(b.id, vec![tag]).unwrap();
        let (own, depot) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Depot", Some(CategoryRole::Investment)),
        );
        let month = |v: &Vault| {
            v.investment_dashboard(12)
                .unwrap()
                .monthly
                .into_iter()
                .find(|m| b.booking_date.starts_with(&m.month))
                .unwrap()
        };
        let before = month(&v);
        let (half, rest) = split(&v, &b, own, depot);
        // the dashboard's month: the depot half is invested, not spent
        let after = month(&v);
        assert_eq!(before.consumption_cents - after.consumption_cents, -rest);
        assert_eq!(after.investment_cents - before.investment_cents, -rest);
        // a tag counts the booking where one of its parts belongs, with those parts only
        let row = |scope, category_id| {
            v.tag_totals(BookingFilter {
                scope,
                category_id,
                ..Default::default()
            })
            .unwrap()
            .into_iter()
            .find(|t| t.tag_id == Some(tag))
            .map(|t| (t.booking_count, t.sum_cents))
        };
        assert_eq!(row(BookingScope::All, None), Some((1, b.amount_cents)));
        assert_eq!(row(BookingScope::Everyday, None), Some((1, half)));
        assert_eq!(row(BookingScope::Investments, None), Some((1, rest)));
        assert_eq!(row(BookingScope::Everyday, Some(depot)), None);
        assert_eq!(row(BookingScope::Investments, Some(depot)), Some((1, rest)));
    }

    #[test]
    fn the_dashboard_months_leave_out_parts_in_other_currencies() {
        let (v, _dir) = demo("split-usd");
        // a dollar cash account with one payment on the day of a recent euro purchase
        let date = purchase(&v).booking_date;
        let usd = v
            .create_offline_account(
                "Dollar".into(),
                crate::models::AccountKind::Cash,
                "USD".into(),
                0,
            )
            .unwrap();
        let id = v
            .save_manual_booking(
                usd,
                None,
                crate::offline::ManualBookingSetup {
                    booking_date: date,
                    amount_cents: -30_00,
                    counterparty: "Diner".into(),
                    purpose: String::new(),
                    category_id: None,
                    note: String::new(),
                },
            )
            .unwrap();
        let b = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| b.id == id)
            .unwrap();
        assert_eq!(b.currency, "USD");
        let month = |v: &Vault| {
            v.investment_dashboard(120)
                .unwrap()
                .monthly
                .into_iter()
                .find(|m| b.booking_date.starts_with(&m.month))
                .map(|m| (m.consumption_cents, m.investment_cents, m.income_cents))
                .unwrap()
        };
        let before = month(&v);
        let (own, depot) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Depot", Some(CategoryRole::Investment)),
        );
        split(&v, &b, own, depot);
        // dollars never enter the euro fields, whole or in parts (#569)
        assert_eq!(month(&v), before);
    }

    #[test]
    fn csv_exports_split_parts_in_order_and_applies_list_filters() {
        let (v, _dir) = demo("split-csv");
        let account = v
            .create_offline_account("Kasse".into(), AccountKind::Cash, "EUR".into(), 0)
            .unwrap();
        let parent = category(&v, "Gemeinsam", None);
        let groceries = v
            .create_category(
                "Lebensmittel".into(),
                Some(parent),
                String::new(),
                String::new(),
            )
            .unwrap();
        let depot = category(&v, "Depot", Some(CategoryRole::Investment));
        let date = "2024-01-03".to_string();
        let id = v
            .save_manual_booking(
                account,
                None,
                crate::offline::ManualBookingSetup {
                    booking_date: date.clone(),
                    amount_cents: -15_000,
                    counterparty: "CSV Test".into(),
                    purpose: String::new(),
                    category_id: None,
                    note: String::new(),
                },
            )
            .unwrap();
        let part = |category_id, amount_cents| TransactionSplitInput {
            uuid: None,
            category_id,
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(
            id,
            vec![
                part(Some(depot), -10_000),
                part(Some(groceries), -6_000),
                part(None, 1_000),
            ],
        )
        .unwrap();
        let other_id = v
            .save_manual_booking(
                account,
                None,
                crate::offline::ManualBookingSetup {
                    booking_date: date.clone(),
                    amount_cents: 200,
                    counterparty: "Rohtext".into(),
                    purpose: String::new(),
                    category_id: Some(groceries),
                    note: String::new(),
                },
            )
            .unwrap();
        let all = BookingFilter {
            account_ids: vec![account],
            date_from: Some(date.clone()),
            date_to: Some(date),
            ..Default::default()
        };
        let csv_amounts = |filter| {
            let csv = v.export_bookings_csv(filter).unwrap();
            csv.lines()
                .skip(1)
                .filter(|line| line.contains(";CSV Test;"))
                .map(|line| line.split(';').nth(6).unwrap().to_string())
                .collect::<Vec<_>>()
        };
        assert_eq!(csv_amounts(all.clone()), ["-100,00", "-60,00", "10,00"]);
        assert_eq!(
            csv_amounts(BookingFilter {
                category_id: Some(parent),
                include_subcategories: true,
                ..all.clone()
            }),
            ["-60,00"]
        );
        assert_eq!(
            csv_amounts(BookingFilter {
                scope: BookingScope::Investments,
                ..all.clone()
            }),
            ["-100,00"]
        );
        let filtered = BookingFilter {
            category_id: Some(parent),
            include_subcategories: true,
            ..all.clone()
        };
        let selected = v
            .list_csv_bookings(filtered.clone(), Some(vec![id, id]), None)
            .unwrap();
        assert_eq!(selected.bookings.len(), 1);
        assert_eq!(selected.bookings[0].id, id);
        assert_eq!(selected.bookings[0].parts[0].amount_cents, -6_000);
        assert!(
            v.list_csv_bookings(filtered.clone(), Some(vec![]), None)
                .unwrap()
                .bookings
                .is_empty()
        );
        let expense_only = BookingFilter {
            direction: BookingDirection::Expense,
            ..filtered.clone()
        };
        assert!(
            v.list_csv_bookings(
                expense_only,
                Some(vec![id, other_id]),
                Some(BookingDirection::Income)
            )
            .unwrap()
            .bookings
            .is_empty()
        );
        let mut ordinary = v
            .list_csv_bookings(
                filtered,
                Some(vec![id, other_id]),
                Some(BookingDirection::Income),
            )
            .unwrap()
            .bookings;
        assert_eq!(ordinary.len(), 1);
        assert_eq!(ordinary[0].id, other_id);
        ordinary[0].merchant_name = "Anzeigename".into();
        let csv = crate::export::export_selection_csv(ordinary);
        assert!(csv.ends_with(";Anzeigename;;Lebensmittel;2,00\n"));

        let uncategorized = BookingFilter {
            uncategorized_only: true,
            with_balances: true,
            ..all
        };
        assert_eq!(csv_amounts(uncategorized.clone()), ["10,00"]);
        let source = v.list_csv_bookings(uncategorized, None, None).unwrap();
        assert_eq!(source.bookings[0].parts[0].amount_cents, 1_000);
        assert!(source.parts_filtered && source.running_balances.is_empty());
        let marked = crate::export::export_selection_csv(source.bookings);
        assert_eq!(marked.lines().count(), 2);
        assert!(marked.ends_with(";CSV Test;;;10,00\n"));
    }

    #[test]
    fn a_scope_keeps_a_split_booking_with_its_matching_parts() {
        let (v, _dir) = demo("split-scope");
        let b = purchase(&v);
        let (own, depot) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Depot", Some(CategoryRole::Investment)),
        );
        let scoped = |scope| BookingFilter {
            scope,
            ..Default::default()
        };
        let before = |scope| flow_of(&v, scoped(scope));
        let (all, invested) = (before(BookingScope::All), before(BookingScope::Investments));
        let (_, rest) = split(&v, &b, own, depot);
        // the depot half is invested, not spent
        let after = flow_of(&v, scoped(BookingScope::All));
        assert_eq!(after.invested_cents - all.invested_cents, -rest);
        assert_eq!(all.consumption_cents - after.consumption_cents, -rest);
        // "Sparpläne" shows the booking with its depot part only, "Alltag" with the rest
        let page = |scope| v.list_page(paged(scoped(scope)), true).unwrap();
        assert!(
            page(BookingScope::Investments)
                .transactions
                .iter()
                .any(|t| t.id == b.id)
        );
        assert!(
            page(BookingScope::Everyday)
                .transactions
                .iter()
                .any(|t| t.id == b.id)
        );
        let now = flow_of(&v, scoped(BookingScope::Investments));
        assert_eq!(now.invested_cents - invested.invested_cents, -rest);
        assert_eq!(now.consumption_cents, invested.consumption_cents);
        // and only the depot category leads to it there (`categories_in_scope`)
        let offered = v.categories_in_scope(BookingScope::Investments).unwrap();
        assert!(offered.contains(&depot) && !offered.contains(&own));
        let offered = v.categories_in_scope(BookingScope::Everyday).unwrap();
        assert!(offered.contains(&own) && !offered.contains(&depot));
        for scope in [
            BookingScope::All,
            BookingScope::Everyday,
            BookingScope::Investments,
        ] {
            same(&v, paged(scoped(scope)));
        }
    }

    #[test]
    fn a_part_without_category_counts_by_merchant_and_text() {
        let (v, _dir) = demo("split-empty-part");
        let b = purchase(&v);
        let (depot, lent) = (
            category(&v, "Depot", Some(CategoryRole::Investment)),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        // the bank booking itself sits in an investment category
        v.set_transaction_category(b.id, Some(depot)).unwrap();
        let all = BookingFilter::default;
        let before = flow_of(&v, all());
        let half = b.amount_cents / 2;
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id,
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(
            b.id,
            vec![part(None, half), part(Some(lent), b.amount_cents - half)],
        )
        .unwrap();
        // its own category no longer counts; the empty part counts by merchant and text,
        // like the purchase before it had a category: as spending
        let after = flow_of(&v, all());
        assert_eq!(
            before.invested_cents - after.invested_cents,
            -b.amount_cents
        );
        assert_eq!(after.consumption_cents - before.consumption_cents, -half);
        same(&v, paged(all()));
        same(
            &v,
            paged(BookingFilter {
                uncategorized_only: true,
                ..Default::default()
            }),
        );
    }

    /// A loan of 1,000 € with `match_expr`.
    fn loan(v: &Vault, match_expr: &str) -> i64 {
        v.create_manual_loan(crate::loans::LoanSetup {
            name: "Kredit".into(),
            original_cents: None,
            anchor_date: "2026-01-01".into(),
            anchor_balance_cents: 1_000_00,
            interest_rate_ppm: None,
            match_expr: match_expr.into(),
        })
        .unwrap()
    }

    fn linked(v: &Vault, id: i64) -> Option<bool> {
        v.list_loan_links()
            .unwrap()
            .into_iter()
            .find(|l| l.transaction_id == id)
            .map(|l| l.by_rule)
    }

    #[test]
    fn a_split_booking_and_a_loan_link_exclude_each_other() {
        let (v, _dir) = demo("split-loan");
        let b = purchase(&v);
        let (own, lent) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        // linked by hand: one whole loan payment, which can't be split until it is unlinked
        let by_hand = loan(&v, "");
        v.set_booking_loan(b.id, Some(by_hand)).unwrap();
        let parts = |a, b2| {
            let part = |category_id, amount_cents| TransactionSplitInput {
                uuid: None,
                category_id: Some(category_id),
                amount_cents,
                note: String::new(),
            };
            vec![
                part(a, b.amount_cents / 2),
                part(b2, b.amount_cents - b.amount_cents / 2),
            ]
        };
        assert!(v.set_transaction_splits(b.id, parts(own, lent)).is_err());
        v.set_booking_loan(b.id, None).unwrap();
        split(&v, &b, own, lent);
        // and a split booking is linked to no loan, by hand or by an expression
        assert!(v.set_booking_loan(b.id, Some(by_hand)).is_err());
        v.update_transaction_text(b.id, b.counterparty.clone(), "Rate KR-4711".into())
            .unwrap();
        loan(&v, "KR-4711");
        v.apply_rules(false).unwrap();
        assert_eq!(linked(&v, b.id), None);
        // once the split is gone, the expression links it again at once, not only with the next
        // rules run (CodeRabbit #2374)
        v.set_transaction_splits(b.id, vec![]).unwrap();
        assert_eq!(linked(&v, b.id), Some(true));
        // splitting drops that link: the parts count by their categories
        split(&v, &b, own, lent);
        assert_eq!(linked(&v, b.id), None);
        // … and replacing the split with a category brings it back too
        v.replace_split_with_category(b.id, Some(own)).unwrap();
        assert_eq!(linked(&v, b.id), Some(true));
        split(&v, &b, own, lent);
        same(&v, paged(BookingFilter::default()));
    }

    #[test]
    fn a_split_booking_has_no_category_of_its_own() {
        let (v, _dir) = demo("split-category");
        let b = purchase(&v);
        let (own, lent) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        v.set_transaction_category(b.id, Some(own)).unwrap();
        let row = |v: &Vault| {
            v.list_transactions(BookingFilter::default())
                .unwrap()
                .transactions
                .into_iter()
                .find(|t| t.id == b.id)
                .unwrap()
        };
        // splitting takes the booking's own category: the parts carry them
        split(&v, &b, own, lent);
        assert_eq!(row(&v).category_id, None);
        assert_eq!(row(&v).category_source, CategorySource::None);
        // a category for the whole booking only replaces the split, in one step
        assert!(v.set_transaction_category(b.id, Some(own)).is_err());
        v.set_transaction_category(b.id, None).unwrap();
        v.replace_split_with_category(b.id, Some(lent)).unwrap();
        assert!(v.list_transaction_splits(b.id).unwrap().is_empty());
        assert_eq!(row(&v).category_id, Some(lent));
        assert_eq!(row(&v).category_source, CategorySource::Manual);
    }

    /// CodeRabbit #2374: replacing a split with a deleted category is refused and keeps the parts.
    #[test]
    fn a_split_is_not_replaced_with_a_deleted_category() {
        let (v, _dir) = demo("split-deleted-category");
        let b = purchase(&v);
        let (own, lent) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        split(&v, &b, own, lent);
        let gone = category(&v, "Weg", None);
        v.delete_category(gone).unwrap();
        assert!(v.replace_split_with_category(b.id, Some(gone)).is_err());
        assert_eq!(v.list_transaction_splits(b.id).unwrap().len(), 2);
        v.replace_split_with_category(b.id, Some(own)).unwrap();
        assert!(v.list_transaction_splits(b.id).unwrap().is_empty());
    }

    #[test]
    fn a_pending_booking_is_not_split() {
        let (v, _dir) = demo("split-pending");
        let b = purchase(&v);
        let part = |amount_cents| TransactionSplitInput {
            uuid: None,
            category_id: None,
            amount_cents,
            note: String::new(),
        };
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET external_id = 'pending-e2e-1' WHERE id = ?1",
                [b.id],
            )
            .unwrap();
        let half = b.amount_cents / 2;
        let err = v
            .set_transaction_splits(b.id, vec![part(half), part(b.amount_cents - half)])
            .unwrap_err();
        // refused for being pending, not for the parts
        assert!(err.to_string().contains("Vorgemerkte"), "{err}");
    }

    #[test]
    fn older_split_bookings_lose_their_category_and_loan_link() {
        let (v, _dir) = demo("split-repair");
        let b = purchase(&v);
        let (own, lent) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        let by_hand = loan(&v, "");
        v.set_booking_loan(b.id, Some(by_hand)).unwrap();
        // what an older version or another device's merge could leave: a manual category and
        // a manual loan link next to a split
        {
            let db = v.db().unwrap();
            let half = b.amount_cents / 2;
            for (pos, (cat, cents)) in [(own, half), (lent, b.amount_cents - half)]
                .into_iter()
                .enumerate()
            {
                db.execute(
                    "INSERT INTO transaction_splits(transaction_id, category_id, amount_cents, uuid, position)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![b.id, cat, cents, format!("part-{pos}"), pos as i64],
                )
                .unwrap();
            }
            db.execute(
                "UPDATE transactions SET category_id = ?2, category_source = 'manual', category_ms = 100, splits_ms = 500
                  WHERE id = ?1",
                params![b.id, own],
            )
            .unwrap();
            crate::planning::enforce_split_rules(&db).unwrap();
            // the cleared category takes the split's stamp: an older copy can't win a later merge
            let stamp: i64 = db
                .query_row(
                    "SELECT category_ms FROM transactions WHERE id = ?1",
                    [b.id],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(stamp, 500);
            // a category stamped after the split: past its own stamp, so a tie can't bring it back
            db.execute(
                "UPDATE transactions SET category_id = ?2, category_source = 'manual', category_ms = 600 WHERE id = ?1",
                params![b.id, own],
            )
            .unwrap();
            crate::planning::enforce_split_rules(&db).unwrap();
            let stamp: i64 = db
                .query_row(
                    "SELECT category_ms FROM transactions WHERE id = ?1",
                    [b.id],
                    |r| r.get(0),
                )
                .unwrap();
            assert_eq!(stamp, 601);
        }
        let t = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|t| t.id == b.id)
            .unwrap();
        assert_eq!(t.category_id, None);
        assert_ne!(t.flow, FlowKind::Loan);
        assert_eq!(linked(&v, b.id), None);
        // the link by hand became an exclusion: no expression of that loan links it again
        let source: String = v
            .db()
            .unwrap()
            .query_row(
                "SELECT source FROM loan_links WHERE transaction_id = ?1",
                [b.id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(source, "excluded");
    }

    #[test]
    fn a_split_booking_is_left_out_where_none_of_its_parts_belongs() {
        let (v, _dir) = demo("split-left-out");
        let b = purchase(&v);
        let (depot, fund, other) = (
            category(&v, "Depot", Some(CategoryRole::Investment)),
            category(&v, "Fonds", Some(CategoryRole::Investment)),
            category(&v, "Leer", None),
        );
        split(&v, &b, depot, fund);
        // on both paths: the light one (a page up to 5,000) and the full one
        let listed = |filter: BookingFilter| {
            let filter = BookingFilter {
                limit: 5_000,
                ..filter
            };
            let light = v.list_transactions(filter.clone()).unwrap();
            let full = {
                let db = v.db().unwrap();
                v.list_page_full(&db, &filter).unwrap()
            };
            let has = |p: &BookingPage| p.transactions.iter().any(|t| t.id == b.id);
            assert_eq!(has(&light), has(&full), "{filter:?}");
            has(&light)
        };
        let only = |category_id| BookingFilter {
            category_id: Some(category_id),
            ..Default::default()
        };
        let scoped = |scope| BookingFilter {
            scope,
            ..Default::default()
        };
        assert!(!listed(only(other)));
        assert!(listed(only(depot)));
        assert!(!listed(scoped(BookingScope::Everyday)));
        assert!(listed(scoped(BookingScope::Investments)));
        let offered = v.categories_in_scope(BookingScope::Everyday).unwrap();
        assert!(!offered.contains(&depot) && !offered.contains(&fund));
        for filter in [
            only(other),
            scoped(BookingScope::Everyday),
            BookingFilter {
                scope: BookingScope::Everyday,
                ..only(depot)
            },
        ] {
            same(&v, paged(filter));
        }
    }

    #[test]
    fn a_row_shows_the_parts_that_belong_where_it_is_listed() {
        let (v, _dir) = demo("split-shown");
        let b = purchase(&v);
        let (own, depot) = (
            category(&v, "Mein Anteil", None),
            category(&v, "Depot", Some(CategoryRole::Investment)),
        );
        let (half, rest) = split(&v, &b, own, depot);
        // the row of `b` on both paths: the light one (a page up to 5,000) and the full one
        let shown = |filter: BookingFilter| {
            let filter = BookingFilter {
                limit: 5_000,
                ..filter
            };
            let row = |p: BookingPage| {
                let t = p.transactions.into_iter().find(|t| t.id == b.id).unwrap();
                assert!(t.split_count >= 2);
                t.shown_cents
            };
            let light = row(v.list_transactions(filter.clone()).unwrap());
            let full = row(v.list_page_full(&v.db().unwrap(), &filter).unwrap());
            assert_eq!(light, full, "{filter:?}");
            light
        };
        let only = |category_id| BookingFilter {
            category_id: Some(category_id),
            ..Default::default()
        };
        let scoped = |scope| BookingFilter {
            scope,
            ..Default::default()
        };
        // filters that each part meets on its own show the parts that pass
        assert_eq!(shown(only(own)), Some(half));
        assert_eq!(shown(only(depot)), Some(rest));
        assert_eq!(shown(scoped(BookingScope::Everyday)), Some(half));
        assert_eq!(shown(scoped(BookingScope::Investments)), Some(rest));
        // the account view and other filters show the whole booking, with its parts
        assert_eq!(shown(BookingFilter::default()), None);
        let row = v
            .list_transactions(BookingFilter {
                limit: 5_000,
                ..Default::default()
            })
            .unwrap()
            .transactions
            .into_iter()
            .find(|t| t.id == b.id)
            .unwrap();
        let parts: Vec<(Option<i64>, &str, i64)> = row
            .parts
            .iter()
            .map(|p| (p.category_id, p.category_name.as_str(), p.amount_cents))
            .collect();
        assert_eq!(
            parts,
            [
                (Some(own), "Mein Anteil", half),
                (Some(depot), "Depot", rest)
            ]
        );
        assert_eq!(row.category_name, "Mein Anteil, Depot");
        assert_eq!(
            shown(BookingFilter {
                account_ids: vec![b.account_id],
                ..Default::default()
            }),
            None
        );
        // and so does a filter every part passes
        split(&v, &b, own, own);
        assert_eq!(shown(only(own)), None);
        assert_eq!(shown(scoped(BookingScope::Everyday)), None);
        // parts of both signs that add up to the whole amount: nothing to show either
        let part = |category_id, amount_cents| TransactionSplitInput {
            uuid: None,
            category_id: Some(category_id),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(
            b.id,
            vec![
                part(own, b.amount_cents),
                part(depot, -5_00),
                part(depot, 5_00),
            ],
        )
        .unwrap();
        assert_eq!(shown(only(own)), None);
        // a category an older version left next to the parts: the row names the parts
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET category_id = ?2, category_source = 'manual' WHERE id = ?1",
                params![b.id, depot],
            )
            .unwrap();
        let named = v
            .list_transactions(BookingFilter {
                limit: 5_000,
                ..Default::default()
            })
            .unwrap()
            .transactions
            .into_iter()
            .find(|t| t.id == b.id)
            .unwrap();
        assert_eq!(named.category_name, "Mein Anteil, Depot");
    }

    #[test]
    fn light_path_matches_the_full_list() {
        let (v, _dir) = demo("list-cache");
        let first_cat = v.list_categories(None, None).unwrap()[3].id;
        let accounts: Vec<i64> = v
            .list_account_groups()
            .unwrap()
            .iter()
            .flat_map(|g| g.accounts.iter().map(|a| a.id))
            .collect();
        for scope in [
            BookingScope::All,
            BookingScope::Everyday,
            BookingScope::Investments,
        ] {
            for (limit, offset, whole_days) in [
                (0, 0, false),
                (10, 0, false),
                (10, 7, true),
                (3, 100, false),
            ] {
                same(
                    &v,
                    BookingFilter {
                        scope,
                        limit,
                        offset,
                        whole_days,
                        ..Default::default()
                    },
                );
            }
        }
        same(
            &v,
            BookingFilter {
                uncategorized_only: true,
                limit: 20,
                ..Default::default()
            },
        );
        same(
            &v,
            BookingFilter {
                category_id: Some(first_cat),
                include_subcategories: true,
                ..Default::default()
            },
        );
        same(
            &v,
            BookingFilter {
                account_ids: vec![accounts[0]],
                direction: BookingDirection::Expense,
                ..Default::default()
            },
        );
        same(
            &v,
            BookingFilter {
                checked: Some(false),
                search: Some("rewe".into()),
                ..Default::default()
            },
        );
        same(
            &v,
            BookingFilter {
                date_from: Some("2000-01-01".into()),
                date_to: Some("2100-01-01".into()),
                limit: 5,
                ..Default::default()
            },
        );
    }

    /// The merchant filter answers from the class cache, and `visit_bookings` skips
    /// the rows a class drops before finishing them.
    #[test]
    fn class_filters_match_finishing_every_booking() {
        let (v, _dir) = demo("class-filters");
        let mut merchants: Vec<String> = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .map(|b| b.merchant.key)
            .collect();
        merchants.sort();
        merchants.dedup();
        assert!(merchants.len() > 3);
        for key in merchants {
            let filter = BookingFilter {
                merchant_key: Some(key),
                ..Default::default()
            };
            same(&v, filter.clone());
            same(
                &v,
                BookingFilter {
                    scope: BookingScope::Everyday,
                    limit: 1,
                    offset: 1,
                    ..filter.clone()
                },
            );
            visits_like_a_full_pass(&v, &filter);
        }
        for scope in [BookingScope::Everyday, BookingScope::Investments] {
            visits_like_a_full_pass(
                &v,
                &BookingFilter {
                    scope,
                    ..Default::default()
                },
            );
        }
    }

    /// Small results reuse the cached `BookingFinisher`: a renamed category must
    /// show on the next read.
    #[test]
    fn a_write_invalidates_the_cached_finisher() {
        let (v, _dir) = demo("finisher-cache");
        let booking = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| b.category_id.is_some())
            .unwrap();
        let read = || {
            let db = v.db().unwrap();
            v.bookings_by_ids(&db, &[booking.id]).unwrap().remove(0)
        };
        assert_eq!(read().category_name, booking.category_name);
        let cat = v
            .list_categories(None, None)
            .unwrap()
            .into_iter()
            .find(|c| Some(c.id) == booking.category_id)
            .unwrap();
        v.update_category(
            cat.id,
            "Umbenannt".into(),
            cat.parent_id,
            cat.sf_symbol,
            cat.color_hex,
        )
        .unwrap();
        assert_eq!(read().category_name, "Umbenannt");
    }

    #[test]
    fn a_write_invalidates_the_classes() {
        let (v, _dir) = demo("classes-write");
        let before = v.list_transactions(BookingFilter::default()).unwrap();
        let cat = v.list_categories(None, None).unwrap();
        let target = before
            .transactions
            .iter()
            .find(|b| b.category_id.is_none())
            .unwrap()
            .id;
        v.set_transaction_category(target, Some(cat[3].id)).unwrap();
        same(&v, BookingFilter::default());
        let after = v.list_transactions(BookingFilter::default()).unwrap();
        let b = after.transactions.iter().find(|b| b.id == target).unwrap();
        assert_eq!(b.category_id, Some(cat[3].id));
    }

    #[test]
    fn security_issuer_logo_matches_known_prefixes() {
        for (name, domain) in [
            ("Vanguard FTSE Global All-Cap", "de.vanguard"),
            ("WisdomTree Global High Dividend", "wisdomtree.eu"),
            ("Boerse Stuttgart EUWAX Gold II", "euwaxgold.de"),
            ("VanEck Morningstar Developed Markets", "vaneck.com"),
            ("iShares Edge MSCI World", "ishares.com"),
        ] {
            assert_eq!(super::security_issuer_logo(name).map(|v| v.0), Some(domain));
        }
        assert!(super::security_issuer_logo("Unknown Fund").is_none());
    }

    #[test]
    fn security_display_name_preserves_full_fund_name() {
        for (purpose, expected) in [
            (
                "Vanguard FTSE All-World High Dividend Yield (Dist) 0.931214 Stk",
                Some("Vanguard FTSE All-World High Dividend Yield (Dist)"),
            ),
            (
                "WisdomTree Global High Dividend (Dist) 3.289473 Stk",
                Some("WisdomTree Global High Dividend (Dist)"),
            ),
            (
                "Boerse Stuttgart EUWAX Gold II 0.919278 Stk",
                Some("Boerse Stuttgart EUWAX Gold II"),
            ),
            (
                "VanEck Morningstar Developed Markets Dividend Leaders (Dist) 1.36215 Stk",
                Some("VanEck Morningstar Developed Markets Dividend Leaders (Dist)"),
            ),
            ("ETF 1,25 Stk.", Some("ETF")),
            ("Kauf ohne Stückzahl", None),
            ("ETF abc Stk", None),
        ] {
            assert_eq!(super::security_display_name(purpose), expected);
        }
    }

    #[test]
    fn moneymoney_security_purchase_category_is_specific() {
        assert!(super::is_imported_security_purchase_category(
            "Ausgaben › Sparen & Anlegen › Wertpapieranlage"
        ));
        assert!(super::is_imported_security_purchase_category(
            "Sparen & Anlegen › Wertpapieranlage"
        ));
        assert!(super::is_imported_security_purchase_category(
            "Ausgaben › SPAREN & INVESTIEREN › ETF-SPARPLÄNE"
        ));
        assert!(!super::is_imported_security_purchase_category(
            "Ausgaben › Sparen & Anlegen › Tagesgeld"
        ));
        assert!(!super::is_imported_security_purchase_category(
            "Ausgaben › Einkaufen › Wertpapieranlage"
        ));
    }

    /// #357: the category sums of the sidebar follow the same amount range as the list.
    #[test]
    fn category_sums_follow_the_amount_range() {
        let dir = TempDir::new("amount-filter-categories");
        let v = Vault::open(dir.join("v.db").to_string_lossy().into(), vec![7u8; 32]).unwrap();
        v.seed_demo_data().unwrap();
        let sum = |cats: &[Category]| {
            cats.iter().filter(|c| c.depth == 0).fold((0, 0), |a, c| {
                (a.0 + c.total_cents, a.1 + c.transaction_count)
            })
        };
        let all = v.list_categories(None, None).unwrap();
        let ranged = |min, max| {
            sum(&v
                .list_categories_filtered_amount(
                    None,
                    None,
                    vec![],
                    None,
                    BookingDirection::All,
                    min,
                    max,
                    vec![],
                    false,
                )
                .unwrap())
        };
        // no range = the plain listing
        assert_eq!(ranged(None, None), sum(&all));
        // below and above a threshold together are everything
        let (lo, hi) = (ranged(None, Some(10_000)), ranged(Some(10_001), None));
        assert!(lo.1 > 0 && hi.1 > 0);
        assert_eq!((lo.0 + hi.0, lo.1 + hi.1), sum(&all));
        // an impossible range leaves nothing
        assert_eq!(ranged(Some(i64::MAX / 2), None), (0, 0));
    }
}
