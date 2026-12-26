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
    FlowKind, MerchantKind, MerchantResolver, MerchantRules, TextSignals, TransferReason,
    classify_with_reason, clean_purpose, payment_method, text_signals,
};
use crate::models::*;
use crate::money::parse_cents;
use crate::planning::entry_sql;
use crate::salary::SalaryInput;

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
    let (flow, transfer_reason) = text_flow(t, t.amount_cents, category_role, bundled.kind);
    t.flow = flow;
    t.transfer_reason = transfer_reason;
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

/// What the text of `t` alone says about an entry with `amount_cents` in a category of
/// `category_role`: the whole booking, or one part of a split booking.
fn text_flow(
    t: &Booking,
    amount_cents: i64,
    category_role: Option<CategoryRole>,
    merchant_kind: MerchantKind,
) -> (FlowKind, Option<TransferReason>) {
    classify_with_reason(
        amount_cents,
        &t.counterparty,
        &t.purpose,
        &t.booking_text,
        merchant_kind,
        category_role,
        t.account_kind,
    )
}

// The list scan never reads rules. Even an unused LEFT JOIN on rule_id can
// prevent SQLite from recognising the covering date index.
const LIST_FROM_SQL: &str = "FROM transactions t JOIN accounts a ON a.id = t.account_id
     LEFT JOIN categories cat ON cat.id = t.category_id AND cat.deleted_ms IS NULL";

/// Display rows also need the live rule id.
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
            transfer_reason: None,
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
    visible: Option<&[i64]>,
) -> Result<(), CoreError> {
    attach_matching_split_parts(db, bookings, visible, None)
}

/// [`attach_split_categories`], keeping only the parts in `matching` (by uuid) when given.
fn attach_matching_split_parts(
    db: &rusqlite::Connection,
    bookings: &mut [Booking],
    visible: Option<&[i64]>,
    matching: Option<&HashSet<String>>,
) -> Result<(), CoreError> {
    // categories of the parts, read once and only when there are splits: full paths (#2528)
    // and the stored name, color and symbol of the live categories
    let category_paths = if bookings.iter().any(|b| b.split_count > 0) {
        Vault::category_paths(db)?
    } else {
        HashMap::new()
    };
    let category_looks: HashMap<i64, (String, String, String)> = if category_paths.is_empty() {
        HashMap::new()
    } else {
        db.prepare(
            "SELECT id, name, COALESCE(color_hex, ''), COALESCE(sf_symbol, '') FROM categories
               WHERE deleted_ms IS NULL",
        )?
        .query_map([], |r| Ok((r.get(0)?, (r.get(1)?, r.get(2)?, r.get(3)?))))?
        .collect::<Result<_, _>>()?
    };
    for chunk in bookings.chunks_mut(500) {
        let ids: Vec<i64> = chunk
            .iter()
            .filter(|b| b.split_count > 0)
            .map(|b| b.id)
            .collect();
        if ids.is_empty() {
            continue;
        }
        // the manual loan linked to a part (#2345) and the loan account's name
        let mut st = db.prepare(&format!(
            "SELECT ll.transaction_id, ll.part_uuid, la.id, la.name
               FROM loan_links ll
               JOIN accounts la ON la.id = ll.loan_account_id AND la.deleted_ms IS NULL AND la.kind = 'loan'
              WHERE ll.transaction_id IN ({}) AND ll.part_uuid != '' AND ll.source != 'excluded'",
            sql_int_list(&ids)
        ))?;
        let loans: HashMap<(i64, String), (i64, String)> = st
            .query_map([], |r| Ok(((r.get(0)?, r.get(1)?), (r.get(2)?, r.get(3)?))))?
            .collect::<Result<_, _>>()?;
        let mut part_tags = crate::tags::part_tags_for_bookings(db, &ids)?;
        let mut parts: HashMap<i64, Vec<BookingPart>> = HashMap::new();
        for (id, stored) in
            crate::planning::parts::load(db, "main", crate::planning::parts::Of::Ids(&ids))?
        {
            for p in stored {
                if let Some(matching) = matching
                    && !matching.contains(&p.uuid)
                {
                    continue;
                }
                // a loan outside `visible` is not shown
                let (loan_account_id, loan_account_name) = match loans.get(&(id, p.uuid.clone())) {
                    Some((loan_id, _)) if visible.is_some_and(|v| !v.contains(loan_id)) => {
                        (None, String::new())
                    }
                    Some((loan_id, loan_name)) => (Some(*loan_id), loan_name.clone()),
                    None => (None, String::new()),
                };
                // a deleted category reads as none
                let live = p.category_id.filter(|c| category_paths.contains_key(c));
                let (category_name, category_color_hex, category_symbol) = live
                    .and_then(|c| category_looks.get(&c))
                    .cloned()
                    .unwrap_or_default();
                let tags = part_tags.remove(&(id, p.uuid.clone())).unwrap_or_default();
                parts.entry(id).or_default().push(BookingPart {
                    tags,
                    category_id: live,
                    category_path: live
                        .and_then(|c| category_paths.get(&c))
                        .map(|c| c.1.clone())
                        .unwrap_or_default(),
                    category_name,
                    category_color_hex,
                    category_symbol,
                    uuid: p.uuid,
                    amount_cents: p.amount_cents,
                    note: p.note,
                    loan_account_id,
                    loan_account_name,
                });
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
    /// Split bookings with a part paid into a Salary category (ADR 0003 rule 3).
    salary_parts: HashSet<i64>,
    paths: HashMap<i64, (String, String, String, String)>,
    salary_ibans: HashSet<String>,
    overrides: HashMap<String, String>,
    own_ibans: HashSet<String>,
    /// Both legs of detected pair transfers with their reason: bank ↔ payment service
    /// (#302), card settlement (#3112).
    pair_transfers: HashMap<i64, TransferReason>,
    /// Live loan links per booking: `(part_uuid, loan_account_id)`, `""` for the
    /// whole booking (#2345 for parts).
    loan_links: HashMap<i64, Vec<(String, i64)>>,
    paypal_accounts: HashSet<i64>,
    /// Merchant recognition with the user's changes (#1373).
    merchants: Arc<MerchantRules>,
}

/// What the caller knows about one entry of a booking, beyond the booking's row:
/// a whole booking takes the salary of its parts, the pair transfer of its
/// booking and its whole-booking loan link; a part only the pair and its own link.
struct EntryFacts {
    salary_part: bool,
    /// The reason when the booking is a leg of a detected pair transfer (#302, #3112).
    pair: Option<TransferReason>,
    /// The entry's manual loan link.
    loan: Option<i64>,
}

impl BookingFinisher {
    fn load(
        db: &rusqlite::Connection,
        merchants: Arc<MerchantRules>,
        refunds: Arc<crate::refunds::Resolved>,
    ) -> Result<Self, CoreError> {
        let paths = Vault::category_paths(db)?;
        let category_roles = Vault::category_roles(db)?;
        // Only a part in a Salary category can count: without such a category nothing is
        // read, else only the splits of these categories (index `split_cat`), not the table.
        let salary_categories: Vec<i64> = category_roles
            .iter()
            .filter(|(_, (role, _))| *role == CategoryRole::Salary)
            .map(|(id, _)| *id)
            .collect();
        let salary_parts: HashSet<i64> = if salary_categories.is_empty() {
            HashSet::new()
        } else {
            let mut st = db.prepare(&format!(
                "SELECT transaction_id FROM transaction_splits
                  WHERE category_id IN ({}) AND amount_cents > 0",
                sql_int_list(&salary_categories)
            ))?;
            st.query_map([], |r| r.get::<_, i64>(0))?
                .collect::<Result<_, _>>()?
        };
        let loan_links = crate::loans::link_map(db)?;
        let salary_ibans = crate::salary::marked_salary_ibans(db)?;
        let overrides = crate::insights::load_overrides(db)?;
        // Own IBANs: uncategorised bookings to / from them are transfers (Issue #94).
        let own_ibans = Vault::own_ibans(db)?;
        let pair_transfers = Vault::pair_transfers(db)?;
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
            salary_parts,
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
        enrich(
            t,
            &self.merchants,
            self.paypal_accounts.contains(&t.account_id),
            t.category_id
                .and_then(|c| self.category_roles.get(&c))
                .map(|&(role, _)| role),
        );
        (t.flow, t.transfer_reason, t.is_salary) = self.entry_flow(
            &SalaryInput::from(&*t),
            (t.flow, t.transfer_reason),
            t.amount_cents,
            t.category_id,
            EntryFacts {
                salary_part: self.salary_parts.contains(&t.id),
                pair: self.pair_transfers.get(&t.id).copied(),
                loan: self.entry_loan(t.id, ""),
            },
            visible,
        );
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
        if let Some(name) = security_name(
            t.flow,
            self.merchants.enabled(),
            &t.merchant.key,
            t.amount_cents,
            &t.category_path,
            &t.purpose,
        ) {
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

    /// Classifies the booking `t` with its parts in one place: the flow of every part
    /// (own amount and category, #1662; part-level manual loan link #2345), then the
    /// booking itself (`finish`). Returns each part with its flow; none for an unsplit booking.
    /// `known`: the class cache's flows of the parts, taken as they are where it has one.
    fn finish_with_parts<'a>(
        &self,
        t: &mut Booking,
        parts: &'a [SplitPart],
        known: Option<&BookingClass>,
        visible: Option<&[i64]>,
    ) -> Vec<(&'a SplitPart, FlowKind)> {
        // The part flows read only the raw booking and this finisher's maps, never what
        // `finish` writes into `t`, so the order of the two does not matter.
        if parts.is_empty() {
            self.finish(t, visible);
            return Vec::new();
        }
        // One merchant lookup per booking: every part has the booking's text.
        let kind = self.merchants.bundled(&t.counterparty, &t.purpose).kind;
        let pair = self.pair_transfers.get(&t.id).copied();
        let entries = parts
            .iter()
            .map(|p| {
                let flow = known
                    .and_then(|c| c.part_flow(&p.uuid))
                    .unwrap_or_else(|| self.part_flow(t, p, kind, pair, visible));
                (p, flow)
            })
            .collect();
        self.finish(t, visible);
        entries
    }

    /// The flow of one part of the split booking `t`, which is not finished yet: the same
    /// rules as the whole booking with the part's amount and category. The booking's
    /// facts the part shares: its merchant `kind` and `pair` (decided: an
    /// uncategorised part of a pair transfer stays a transfer). Only
    /// the part's own manual loan link counts, and only a part in a Salary category.
    fn part_flow(
        &self,
        t: &Booking,
        part: &SplitPart,
        kind: MerchantKind,
        pair: Option<TransferReason>,
        visible: Option<&[i64]>,
    ) -> FlowKind {
        // like `enrich` for the whole booking: the text decides first, the category after
        let role = part
            .category_id
            .and_then(|c| self.category_roles.get(&c))
            .map(|&(role, _)| role);
        let classified = text_flow(t, part.amount_cents, role, kind);
        let loan = self.entry_loan(t.id, &part.uuid);
        self.entry_flow(
            &SalaryInput::from(t),
            classified,
            part.amount_cents,
            part.category_id,
            EntryFacts {
                salary_part: false,
                pair,
                loan,
            },
            visible,
        )
        .0
    }

    /// The live loan link of one entry of a booking (`part_uuid` empty for the
    /// whole booking).
    fn entry_loan(&self, transaction_id: i64, part_uuid: &str) -> Option<i64> {
        self.loan_links
            .get(&transaction_id)?
            .iter()
            .find(|(u, _)| u == part_uuid)
            .map(|(_, loan)| *loan)
    }

    fn has_hidden_part_loan(&self, transaction_id: i64, visible: &[i64]) -> bool {
        self.loan_links.get(&transaction_id).is_some_and(|v| {
            v.iter()
                .any(|(u, loan)| !u.is_empty() && !visible.contains(loan))
        })
    }

    /// The flow of one entry of the booking (the whole booking or one of its parts) from
    /// its amount and category. `classified`: what the booking's text alone says
    /// (`text_flow`); the category may correct it. `facts`: what the caller knows about
    /// the entry in this booking (`EntryFacts`). Returns the flow, its transfer
    /// reason and whether the entry is salary.
    fn entry_flow(
        &self,
        salary: &SalaryInput<'_>,
        (mut flow, mut transfer_reason): (FlowKind, Option<TransferReason>),
        amount_cents: i64,
        category_id: Option<i64>,
        facts: EntryFacts,
        visible: Option<&[i64]>,
    ) -> (FlowKind, Option<TransferReason>, bool) {
        let (category_role, role_chosen) =
            match category_id.and_then(|c| self.category_roles.get(&c)) {
                Some(&(role, chosen)) => (Some(role), chosen),
                None => (None, false),
            };
        let transfer_category = category_role == Some(CategoryRole::Neutral);
        let category_path = category_id
            .and_then(|c| self.paths.get(&c))
            .map_or("", |(_, path, _, _)| path.as_str());
        // money into a Salary category, also a part of a split booking, is salary, unless the
        // booking is marked as not salary (ADR 0003 rule 3); a part without that category is not
        let into_salary =
            amount_cents > 0 && (category_role == Some(CategoryRole::Salary) || facts.salary_part);
        let is_salary = salary.is_salary(amount_cents, &self.salary_ibans)
            || (into_salary && salary.flag.is_none());
        // A salary without a category stays income although its booking text names a transfer
        // (comdirect: "Übertrag / Überweisung"); with a category its role decides below.
        if is_salary && flow == FlowKind::Transfer && category_id.is_none() {
            flow = FlowKind::Income;
            transfer_reason = None;
        }
        // An explicit category also beats the transfer wording of the booking
        // text: MoneyMoney types internal transfers "Umbuchung" (Issue #94), so
        // a categorised credit ("Sonstige Einnahmen") on the child's account
        // must not silently drop out of the figures; its role decides as for any
        // other booking (ADR 0003 rule 4). Uncategorised bookings keep the wording heuristic.
        if flow == FlowKind::Transfer && category_id.is_some() && !transfer_category {
            flow = crate::merchants::flow_by_role(category_role, amount_cents);
            transfer_reason = None;
        }
        // MoneyMoney imports can retain their category names without a built-in
        // GiroCrab category role. Recognise the specific security-purchase category
        // rather than treating every custom savings category as an investment.
        // This runs on reads, so previously imported bookings are covered too.
        // A role chosen in GiroCrab (#931) wins over the name.
        // Only flows the role and direction decided: a sale in a Consumption category is
        // no refund.
        let by_role = matches!(flow, FlowKind::Income | FlowKind::Consumption);
        if !transfer_category
            && !role_chosen
            && by_role
            && ((amount_cents < 0 && is_imported_security_purchase_category(category_path))
                || (amount_cents > 0 && is_security_sale_category(category_path)))
        {
            flow = FlowKind::Investment;
            transfer_reason = None;
        }
        // Booking between two own accounts. A transfer-named category always wins.
        // Both transfer heuristics — the counterparty-IBAN check and `classify()`'s
        // transfer wording in the booking text (MoneyMoney types internal transfers
        // "Umbuchung", comdirect "Übertrag / Überweisung") — only apply to bookings
        // the user has not categorised and that `classify()` did not already see as
        // investment: an explicit category ("Sonstige Einnahmen" on a child's
        // account) or an ETF savings plan on a depot settlement account must keep its
        // flow (Issue #94).
        let own_transfer = transfer_category
            || (category_id.is_none() && flow != FlowKind::Investment && {
                // normalised only here: most entries are categorised
                let iban = normalize_iban(salary.iban);
                !iban.is_empty() && self.own_ibans.contains(&iban)
            });
        let pair = facts
            .pair
            .filter(|_| category_id.is_none() && flow != FlowKind::Investment);
        if own_transfer || pair.is_some() {
            flow = FlowKind::Transfer;
            transfer_reason = if transfer_category {
                Some(TransferReason::NeutralCategory)
            } else if own_transfer {
                Some(TransferReason::OwnAccount)
            } else {
                pair
            };
        }
        // like loan links: with `visible` accounts only links to visible loans count
        if let Some(loan) = facts.loan {
            flow = match visible {
                Some(v) if !v.contains(&loan) => FlowKind::Transfer,
                _ => FlowKind::Loan,
            };
            transfer_reason =
                (flow == FlowKind::Transfer).then_some(TransferReason::LoanOutsideView);
        }
        (flow, transfer_reason, is_salary)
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

    /// [`Self::filter_clauses`] without the share, where a split booking also needs one part
    /// that meets the filter's part conditions by itself (loan view with a category or tags:
    /// the loan link and the tag on the same part, #2345, #2773).
    pub(crate) fn filter_clauses_by_part(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<(String, String, Vec<Box<dyn ToSql>>), CoreError> {
        let f = self.filter_sql(db, filter)?;
        let mut where_sql = f.where_sql;
        if !f.part_condition.is_empty() {
            where_sql.push_str(&format!(
                " AND (NOT {} OR EXISTS (SELECT 1 FROM transaction_splits sp \
                 WHERE sp.transaction_id = t.id{}))",
                entry_sql::is_split("t"),
                f.part_condition
            ));
        }
        Ok((f.cte, where_sql, f.args))
    }

    fn filter_sql(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<FilterSql, CoreError> {
        if filter.cursor.is_some() && filter.offset > 0 {
            return Err(CoreError::invalid(tr(
                "Ein Buchungs-Cursor darf nicht zusammen mit einem Offset verwendet werden.",
            )));
        }
        // linked refunds netted when the user chose so (#714), for links whose other booking
        // lies in the accounts this filter sums (`totals_set` in a totals context)
        let refund_scope = if self.refund_offsets_ready(db)? {
            let accounts: Vec<i64> = match totals_set(db, filter)?.accounts {
                Some(set) if set.is_empty() => vec![-1], // "none": nothing nets
                Some(set) => set.into_iter().collect(),
                None => filter.account_ids.clone(),
            };
            Some(crate::refunds::scope_sql(&accounts))
        } else {
            None
        };
        let mut wh: Vec<String> = vec![LIVE_BOOKINGS_SQL.into()];
        if filter.exclude_archived_accounts && filter.account_ids.is_empty() {
            wh.push("a.archived_unix IS NULL".into());
        }
        let mut args: Vec<Box<dyn ToSql>> = vec![];
        let mut cte = String::new();
        let mut loan_filter_ids: Vec<i64> = Vec::new();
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
            if filter.exclude_archived_accounts {
                // Only direct selections may include archived owners. Capture the predicate
                // before loan references and manual links widen the account scope (#3485).
                wh.push(format!("(a.archived_unix IS NULL OR {clause})"));
            }
            // Loan view: also surface bookings of other accounts (e.g. the Girokonto's
            // monthly "Zins / Tilgung" debits) that reference the loan's IBAN / account number.
            // Only for loans without bookings of their own (#1783): a loan whose bank delivers
            // its own bookings already shows the payment as a credit, and the debit from the
            // other account would list (and sum) the same payment twice.
            let loans: Vec<(i64, String, String)> = {
                let mut q = db
                    .prepare("SELECT id, iban, account_number FROM accounts WHERE kind = 'loan' AND deleted_ms IS NULL")?;
                let rows = q.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let loan_ids: Vec<i64> = loans.iter().map(|l| l.0).collect();
            for (id, iban, number) in loans.iter().filter(|l| filter.account_ids.contains(&l.0)) {
                loan_filter_ids.push(*id);
                let has_own: bool = db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM transactions WHERE account_id = ?1 AND deleted_ms IS NULL)",
                    [id],
                    |r| r.get(0),
                )?;
                if has_own {
                    continue;
                }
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
            }
            // manual loans (#36, #2345): bookings or split parts linked by hand or by expression
            clause.push_str(&format!(
                " OR t.id IN (SELECT l.transaction_id FROM loan_links l \
                               JOIN accounts la ON la.id = l.loan_account_id AND la.deleted_ms IS NULL AND la.kind = 'loan' \
                               WHERE l.source != 'excluded' AND l.loan_account_id IN ({}) \
                                 AND (l.part_uuid = '' OR EXISTS (SELECT 1 FROM transaction_splits sp \
                                                                   WHERE sp.transaction_id = l.transaction_id \
                                                                     AND sp.uuid = l.part_uuid)))",
                sql_int_list(&filter.account_ids)
            ));
            wh.push(format!("({clause})"));
        }
        // Category filters follow `planning::effective_sql`: a split booking belongs
        // to the categories of its parts (never to its own category).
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
        if let Some(from) = filter.date_from.as_ref().filter(|s| !s.is_empty()) {
            args.push(Box::new(from.clone()));
            wh.push(format!("t.booking_date >= ?{}", args.len()));
        }
        if let Some(to) = filter.date_to.as_ref().filter(|s| !s.is_empty()) {
            args.push(Box::new(to.clone()));
            wh.push(format!("t.booking_date <= ?{}", args.len()));
        }
        // Category and tags (#228: none at all, or every listed tag) are conditions on one
        // entry: a split booking passes when one of its parts meets all of them (#2773), and
        // only those parts count in the KPI sums (`share_sql`).
        let mut entry: Vec<String> = Vec::new();
        if let Some(m) = &cat_match {
            entry.push(format!("{} {m}", entry_sql::CATEGORY));
        }
        if filter.untagged_only {
            entry.push(entry_sql::untagged());
        } else {
            let mut tag_ids = filter.tag_ids.clone();
            tag_ids.sort_unstable();
            tag_ids.dedup();
            for tag in tag_ids {
                args.push(Box::new(tag));
                entry.push(entry_sql::tagged(&format!("?{}", args.len())));
            }
        }
        let entry_condition = (!entry.is_empty()).then(|| entry.join(" AND "));
        let share_sql = match &entry_condition {
            Some(c) => {
                wh.push(entry_sql::entry_match(c));
                let scope = refund_scope.as_deref();
                format!(
                    "COALESCE((SELECT SUM({}) FROM transaction_splits sp WHERE sp.transaction_id = t.id AND {}), {})",
                    entry_sql::part_amount("sp", scope),
                    entry_sql::for_part(c, "sp"),
                    entry_sql::whole_amount(scope)
                )
            }
            None => entry_sql::whole_amount_total(refund_scope.as_deref()),
        };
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
                         OR t.note LIKE ?{n} ESCAPE '\\' \
                         OR EXISTS (SELECT 1 FROM transaction_splits sp \
                                    LEFT JOIN categories spc ON spc.id = sp.category_id AND spc.deleted_ms IS NULL \
                                    WHERE sp.transaction_id = t.id \
                                      AND (spc.name LIKE ?{n} ESCAPE '\\' OR sp.note LIKE ?{n} ESCAPE '\\'))"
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
        let part_share_sql = crate::planning::entry_sql::part_amount("sp", refund_scope.as_deref());
        let mut part_condition = entry_condition
            .as_ref()
            .map(|c| format!(" AND {}", entry_sql::for_part(c, "sp")))
            .unwrap_or_default();
        // Loan view (#2345): when a split booking of another account is pulled in by part-level
        // loan links, only those linked parts count and show (`shown_cents`). Only live loan
        // accounts in `filter.account_ids` match `loan_links` (a former loan turned into Cash
        // must not distort an active loan's part filter).
        if !loan_filter_ids.is_empty() {
            let accts = sql_int_list(&filter.account_ids);
            let loan_accts = sql_int_list(&loan_filter_ids);
            part_condition.push_str(&format!(
                " AND (t.account_id IN ({accts}) \
                   OR NOT EXISTS (SELECT 1 FROM loan_links l \
                                   WHERE l.transaction_id = t.id AND l.part_uuid != '' \
                                     AND l.source != 'excluded' AND l.loan_account_id IN ({loan_accts})) \
                   OR EXISTS (SELECT 1 FROM loan_links l \
                               WHERE l.transaction_id = t.id AND l.part_uuid = sp.uuid \
                                 AND l.source != 'excluded' AND l.loan_account_id IN ({loan_accts})))"
            ));
        }
        let parts_as_stored = part_condition.is_empty() && refund_scope.is_none();
        if let Some(cursor) = &filter.cursor {
            let p_date = args.len() + 1;
            let p_id = args.len() + 2;
            args.push(Box::new(cursor.booking_date.clone()));
            args.push(Box::new(cursor.id));
            wh.push(format!(
                "(t.booking_date < ?{p_date} OR (t.booking_date = ?{p_date} AND t.id < ?{p_id}))"
            ));
        }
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

    /// One enriched live booking, masking unshared loans outside `visible` like `booking_page_after`.
    pub(crate) fn booking_by_id_visible(
        &self,
        db: &rusqlite::Connection,
        id: i64,
        visible: &[i64],
    ) -> Result<Option<Booking>, CoreError> {
        let sql = booking_select(
            "",
            &format!("{LIVE_BOOKINGS_SQL} AND t.id = ?1"),
            "t.amount_cents",
        );
        Ok(self
            .finished_bookings(db, &sql, [id], Some(visible))?
            .into_iter()
            .next())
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
        visit: impl FnMut(&[Entry<'_>], Booking),
    ) -> Result<(), CoreError> {
        let f = self.filter_sql(db, filter)?;
        self.visit_bookings_matching(db, filter, &f, None, visit)
    }

    /// `visit_bookings`, optionally recording the exact parts that pass for CSV export.
    fn visit_bookings_matching(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
        f: &FilterSql,
        mut matching: Option<&mut HashSet<String>>,
        mut visit: impl FnMut(&[Entry<'_>], Booking),
    ) -> Result<(), CoreError> {
        let sql = booking_select(&f.cte, &f.where_sql, &f.share_sql);
        let args = params_from_iter(f.args.iter().map(|b| b.as_ref()));
        let cached = self.cached_booking_classes(db);
        // the rows the class cache drops are skipped only where the filter needs a class
        let skips = filters_by_class(filter);
        // parts that count with their stored amount: the class cache has them, when filled
        let stored = cached.as_ref().filter(|_| f.parts_as_stored);
        let finisher = self.booking_finisher(db)?;
        // the parts a filter that needs them reads; filled for the first booking the class cache lacks
        let split: std::cell::OnceCell<HashMap<i64, Vec<SplitPart>>> = std::cell::OnceCell::new();
        if stored.is_none() {
            let _ = split.set(Self::split_parts(db, f)?);
        }
        let mut stmt = db.prepare(&sql)?;
        let mut rows = stmt.query(args)?;
        let mut entries: Vec<Entry<'_>> = Vec::new();
        while let Some(row) = rows.next()? {
            let id: i64 = row.get(0)?;
            let class = cached.as_ref().and_then(|c| c.get(&id));
            if skips && class.is_some_and(|c| !c.kept_by(filter)) {
                continue;
            }
            let (share, mut t) = booking_from_row(row)?;
            entries.clear();
            // a split booking's entries are its parts; any other booking is its own entry
            let is_split = match stored.and_then(|c| c.get(&id)) {
                Some(c) => {
                    finisher.finish(&mut t, None);
                    c.push_entries(&mut entries);
                    c.is_split()
                }
                None => {
                    // the class cache may already have the flows of the parts
                    if split.get().is_none() {
                        let _ = split.set(Self::split_parts(db, f)?);
                    }
                    let own = split.get().and_then(|s| s.get(&id));
                    for (p, flow) in finisher.finish_with_parts(
                        &mut t,
                        own.map_or(&[][..], Vec::as_slice),
                        class,
                        None,
                    ) {
                        entries.push(Entry {
                            part_uuid: Some(p.uuid.as_str()),
                            flow,
                            share: p.share,
                        });
                    }
                    // also when `part_condition` left none of its parts (`split_count` from `finish`)
                    own.is_some() || t.split_count > 0
                }
            };
            if !is_split {
                entries.push(Entry {
                    part_uuid: None,
                    flow: t.flow,
                    share,
                });
            }
            // A split booking whose parts all failed `part_condition` (e.g. loan view + another
            // part's category) has no entry and is dropped, never emitted as an unsplit
            // booking (#2345).
            if entries.is_empty() {
                continue;
            }
            entries.retain(|e| {
                if !keeps(filter, e.flow, &t.merchant.key) {
                    return false;
                }
                if let (Some(matches), Some(uuid)) = (matching.as_deref_mut(), e.part_uuid) {
                    matches.insert(uuid.to_owned());
                }
                true
            });
            if !entries.is_empty() {
                visit(&entries, t);
            }
        }
        Ok(())
    }
    /// The entries of finished `bookings`, each with its part uuid (`None` for the whole
    /// booking), own flow and stored amount, by booking (#1662). For callers that read
    /// finished bookings themselves (local interface `transactions` and `summary`): an
    /// unsplit booking is its own entry, straight from the booking; only the split ones
    /// come from the class cache when it is filled, else they are read again and classified.
    pub(crate) fn entry_flows(
        &self,
        db: &rusqlite::Connection,
        bookings: &[Booking],
        visible: Option<&[i64]>,
    ) -> Result<HashMap<i64, Vec<(Option<String>, FlowKind, i64)>>, CoreError> {
        // every booking is its own entry; a split booking's parts replace it below (where one is
        // missing, the whole booking stays, as the summary always counted it)
        let mut out: HashMap<i64, Vec<(Option<String>, FlowKind, i64)>> = bookings
            .iter()
            .map(|t| (t.id, vec![(None, t.flow, t.amount_cents)]))
            .collect();
        let split: Vec<&Booking> = bookings.iter().filter(|t| !t.parts.is_empty()).collect();
        if split.is_empty() {
            return Ok(out);
        }
        let ids: Vec<i64> = split.iter().map(|t| t.id).collect();
        let mut finisher: Option<Arc<BookingFinisher>> = None;
        let hidden_loan = if let Some(v) = visible {
            let f = self.booking_finisher(db)?;
            let hidden =
                !f.loan_links.is_empty() && ids.iter().any(|id| f.has_hidden_part_loan(*id, v));
            finisher = Some(f);
            hidden
        } else {
            false
        };
        // the classes cover every live booking of this connection's data; skip them only when
        // `visible` hides a manual loan linked to a split part (it must read as Transfer)
        if !hidden_loan && let Some(classes) = self.cached_booking_classes(db) {
            for id in &ids {
                if let Some(parts) = classes.get(id).filter(|c| c.is_split()) {
                    out.insert(*id, parts.owned_entries());
                }
            }
            return Ok(out);
        }
        let sql = booking_select(
            "",
            &format!("t.id IN ({})", sql_int_list(&ids)),
            "t.amount_cents",
        );
        let parts: HashMap<i64, Vec<SplitPart>> =
            crate::planning::parts::load(db, "main", crate::planning::parts::Of::Ids(&ids))?
                .into_iter()
                .map(|(id, parts)| {
                    (
                        id,
                        parts
                            .into_iter()
                            .map(|p| SplitPart {
                                uuid: p.uuid,
                                category_id: p.category_id,
                                amount_cents: p.amount_cents,
                                share: p.amount_cents,
                            })
                            .collect(),
                    )
                })
                .collect();
        let finisher = match finisher {
            Some(f) => f,
            None => self.booking_finisher(db)?,
        };
        let mut stmt = db.prepare(&sql)?;
        for row in stmt.query_map([], booking_from_row)? {
            let (_, mut t) = row?;
            let Some(parts) = parts.get(&t.id) else {
                continue;
            };
            let entries = finisher
                .finish_with_parts(&mut t, parts, None, visible)
                .into_iter()
                .map(|(p, flow)| (Some(p.uuid.clone()), flow, p.amount_cents))
                .collect();
            out.insert(t.id, entries);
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
        attach_split_categories(db, &mut out, visible)?;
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
        "UPDATE transactions SET category_id = ?1, rule_id = NULL,
            category_source = CASE WHEN ?1 IS NULL THEN 'none' ELSE 'manual' END,
            category_ms = MAX(category_ms + 1, ?3),
            advanzia_category_clear_ms = CASE WHEN ?1 IS NULL AND
                (external_id LIKE 'pending-hold-portal-advanzia-%' OR external_id LIKE 'advanzia-hold-%')
                THEN MAX(category_ms + 1, ?3) ELSE advanzia_category_clear_ms END
          WHERE id = ?2",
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
        BookingScope::Everyday => flow != FlowKind::Investment,
        BookingScope::Investments => flow == FlowKind::Investment,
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

/// Whether `filter` keeps only the parts of a split booking with its tags (#2773).
fn narrows_by_tags(filter: &BookingFilter) -> bool {
    !filter.tag_ids.is_empty() || filter.untagged_only
}

/// Whether `filter` names a condition a part of a split booking must meet by itself
/// (category or tags), so a loan link on another part of it does not count (#2345, #2773).
fn narrows_parts(filter: &BookingFilter) -> bool {
    filter.category_id.is_some() || narrows_by_tags(filter)
}

/// Whether `ids` contains at least one live loan account (#2345).
pub(crate) fn has_loan_account(db: &rusqlite::Connection, ids: &[i64]) -> Result<bool, CoreError> {
    if ids.is_empty() {
        return Ok(false);
    }
    Ok(db.query_row(
        &format!(
            "SELECT EXISTS(SELECT 1 FROM accounts WHERE kind = 'loan' AND deleted_ms IS NULL AND id IN ({}))",
            sql_int_list(ids)
        ),
        [],
        |r| r.get::<_, bool>(0),
    )?)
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
        // Filters on the enriched booking (`filters_by_class`), or loan view + category or tag
        // filter where only part-level evaluation knows whether the same part matches (#2345):
        // take the ids from `visit_bookings`, so the update touches exactly what the list shows.
        let needs_visit = filters_by_class(&filter)
            || (narrows_parts(&filter) && has_loan_account(&*self.db()?, &filter.account_ids)?);
        if needs_visit {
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

    /// Deletes bookings of any account, e.g. duplicates after an import (#2502).
    /// Soft, so the deletion reaches other devices. A booking the bank delivered
    /// to an account with a connection comes back when a fetch delivers it again
    /// (`withdraw_booking`); imported (MoneyMoney id or fingerprint), manual and
    /// pending ones stay deleted. A computed balance follows its bookings
    /// (offline accounts as `delete_manual_booking`). Ids that are unknown or
    /// already deleted are skipped; returns how many bookings went.
    pub fn delete_bookings(&self, booking_ids: Vec<i64>) -> Result<u32, CoreError> {
        use rusqlite::OptionalExtension;
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let mut accounts = Vec::new();
        let mut deleted = 0;
        let now = crate::dates::now_ms();
        for id in booking_ids {
            let row: Option<(i64, bool)> = tx
                .query_row(
                    "SELECT t.account_id, a.connection_id IS NOT NULL
                            AND t.external_id NOT LIKE 'mm-%' AND t.import_fp = ''
                            AND t.external_id NOT LIKE 'manual-%'
                            AND t.external_id NOT LIKE 'pending-%'
                            AND t.external_id NOT LIKE 'advanzia-hold-%'
                       FROM transactions t JOIN accounts a ON a.id = t.account_id
                      WHERE t.id = ?1 AND t.deleted_ms IS NULL",
                    [id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((account, from_bank)) = row else {
                continue;
            };
            if !accounts.contains(&account) {
                crate::offline::anchor_before_delete(&tx, account)?;
                accounts.push(account);
            }
            if from_bank {
                crate::sync_merge::withdraw_booking(&tx, id, now)?;
            } else {
                crate::sync_merge::soft_delete_booking(&tx, id)?;
            }
            deleted += 1;
        }
        for account in accounts {
            crate::opening_balance::refresh(&tx, account)?;
        }
        tx.commit()?;
        Ok(deleted)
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
        // Loan view + category or tag filter (#2345, #2773): a booking can have one part linked
        // to the loan and another part in the category or with the tag; only `list_page` checks
        // that the same part matches.
        if narrows_parts(&filter) && has_loan_account(&db, &filter.account_ids)? {
            drop(db);
            return Ok(self.list_page(filter, false)?.total_count);
        }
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

    /// The bookings with these ids, read like rows of `list_transactions` (same
    /// fields, tags and split parts), newest first. An id whose booking is
    /// gone (deleted, merged on sync) is left out. Only the asked rows are read,
    /// so it stays cheap right after a write: apps use it to show the bookings
    /// they hold (inspector, sheets) at the new state (#2710).
    pub fn list_bookings_by_ids(&self, ids: Vec<i64>) -> Result<Vec<Booking>, CoreError> {
        self.bookings_by_ids(&*self.db()?, &ids)
    }

    /// The KPI share ([`BookingKpiShare`]) of each of these bookings, with the rules of the
    /// list's sums (`list_page`: flow by role, each split part with its own, linked refunds
    /// netted when the user chose so). Every currency is kept apart (#569), whatever the
    /// number of accounts. Accounts switched off for the totals (`include_in_total`) count here,
    /// like the list over one such account, and are not left out like the tiles over all accounts.
    /// An id whose booking is gone is left out; empty ids read nothing.
    /// Apps use it for totals of bookings they hold (a selection, a printout).
    pub fn booking_kpi_shares(&self, ids: Vec<i64>) -> Result<Vec<BookingKpiShare>, CoreError> {
        self.booking_kpi_shares_for_filter(ids, BookingFilter::default())
    }

    /// Like [`Self::booking_kpi_shares`], narrowing split parts by `filter`'s part filters
    /// (`account_ids` for loan-linked parts, `category_id` / `include_subcategories`,
    /// `uncategorized_only`, `scope`) so filtered printouts and exports match the displayed
    /// shares (#1662).
    pub fn booking_kpi_shares_for_filter(
        &self,
        ids: Vec<i64>,
        filter: BookingFilter,
    ) -> Result<Vec<BookingKpiShare>, CoreError> {
        self.kpi_shares_locked(&*self.db()?, &ids, filter)
    }

    /// Ids of the categories that hold bookings of the booking `scope`, matched like
    /// `planning::entry_sql::entry_match`: an unsplit booking by its own category, a split booking only by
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
        // the same effective set as the EUR page sums (#337); what they leave out is added here
        let scope = totals_set(&db, &filter)?;
        let mut per: std::collections::BTreeMap<String, SelectionFlow> = Default::default();
        self.visit_bookings(&db, &filter, |parts, t| {
            if scope.has(t.account_id) && !scope.counts_currency(&t.currency) {
                let sums = per.entry(t.currency.to_uppercase()).or_default();
                for e in parts {
                    sums.add(e.flow, e.share);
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

pub(crate) struct KeptEntry {
    pub id: i64,
    pub part: String,
    pub share: i64,
    pub other_currency: Option<String>,
}

impl Vault {
    /// Booking ID, part UUID, share and any separate currency of every entry `filter` keeps, for aggregates over
    /// a filter (tag totals, #228): an unsplit booking once with part `""`, a split booking
    /// with each part the filter's category and tags match (#1662, #2773). Where the filter
    /// `filters_by_class` or names a loan, the parts SQL can't apply (`keeps`) come from
    /// `booking_classes` per entry. Entries of one booking follow each other. Bookings in
    /// other currencies keep their share separately from the main sum (#2346).
    pub(crate) fn kept_entries(
        &self,
        db: &rusqlite::Connection,
        filter: &BookingFilter,
    ) -> Result<Vec<KeptEntry>, CoreError> {
        let classes = if filters_by_class(filter) || has_loan_account(db, &filter.account_ids)? {
            Some(self.booking_classes(db)?)
        } else {
            None
        };
        let f = self.filter_sql(db, filter)?;
        let sql = format!(
            "{}SELECT t.id, {}, t.currency {BOOKING_FROM_SQL} WHERE {}",
            f.cte, f.share_sql, f.where_sql
        );
        // split bookings once (few), not an EXISTS per booking
        let split_ids: HashSet<i64> = db
            .prepare("SELECT DISTINCT transaction_id FROM transaction_splits")?
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        let split = Self::split_parts(db, &f)?;
        let mut stmt = db.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(f.args.iter().map(|b| b.as_ref())), |r| {
            Ok((
                r.get::<_, i64>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        let scope = SumsScope::every_booking(sum_account_count(&filter.account_ids));
        let mut out = Vec::new();
        // whether `filter` keeps the entry (part `None`: the whole booking) by its class
        let kept = |id: i64, part: Option<&str>| -> bool {
            let Some(classes) = &classes else {
                return true;
            };
            // the classes cover every live booking of this connection's data; a part the
            // class lacks can't happen at the same data stamp
            let Some(c) = classes.get(&id) else {
                return false;
            };
            let flow = match part {
                Some(uuid) => c.part_flow(uuid),
                None => {
                    let mut flow = None;
                    c.add_shares(None, 0, |f, _| flow = Some(f));
                    flow
                }
            };
            flow.is_some_and(|flow| keeps(filter, flow, &c.merchant))
        };
        for row in rows {
            let (id, share, currency) = row?;
            let other_currency =
                (!scope.counts_currency(&currency)).then(|| currency.to_uppercase());
            if !split_ids.contains(&id) {
                if kept(id, None) {
                    out.push(KeptEntry {
                        id,
                        part: String::new(),
                        share,
                        other_currency,
                    });
                }
                continue;
            }
            for p in split.get(&id).map(Vec::as_slice).unwrap_or_default() {
                if kept(id, Some(&p.uuid)) {
                    out.push(KeptEntry {
                        id,
                        part: p.uuid.clone(),
                        share: p.share,
                        other_currency: other_currency.clone(),
                    });
                }
            }
        }
        Ok(out)
    }
}

/// One entry of a booking as a visit hands it to a sum: the whole booking (`part_uuid`
/// `None`) or one part of a split booking, with its classification and counted share.
pub(crate) struct Entry<'a> {
    pub(crate) part_uuid: Option<&'a str>,
    pub(crate) flow: FlowKind,
    pub(crate) share: i64,
}

/// Which bookings enter the sums of a selection: the accounts (of the totals set, #337)
/// and the currency rule (`planning::counts_in_sums`). Built once per call.
pub(crate) struct SumsScope {
    /// `None`: every account.
    pub(crate) accounts: Option<HashSet<i64>>,
    account_count: usize,
}

impl SumsScope {
    /// No totals set: every account, only the currency rule applies.
    pub(crate) fn every_booking(account_count: usize) -> Self {
        Self {
            accounts: None,
            account_count,
        }
    }

    /// Whether the booking of `account_id` in `currency` enters the sums.
    pub(crate) fn counts(&self, account_id: i64, currency: &str) -> bool {
        self.has(account_id) && self.counts_currency(currency)
    }

    /// Whether amounts in `currency` are added over the selection (#1049, #569).
    pub(crate) fn counts_currency(&self, currency: &str) -> bool {
        crate::planning::counts_in_sums(self.account_count, currency)
    }

    /// Whether an account of any currency is in the scope.
    pub(crate) fn has(&self, account_id: i64) -> bool {
        self.accounts
            .as_ref()
            .is_none_or(|set| set.contains(&account_id))
    }
}

/// The number of accounts a selection sums in (`counts_in_sums`): the same id twice
/// is one account.
pub(crate) fn sum_account_count(account_ids: &[i64]) -> usize {
    account_ids.iter().copied().collect::<HashSet<_>>().len()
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
    /// The booking's entries: a split one its parts (uuid, flow, stored amount; #1662),
    /// which count instead of `flow`; any other booking itself (`flow`). Inline, so an
    /// unsplit booking costs no allocation.
    entries: ClassEntries,
}

enum ClassEntries {
    Whole(FlowKind),
    Parts(Box<[(Box<str>, FlowKind, i64)]>),
}

impl ClassEntries {
    fn parts(&self) -> &[(Box<str>, FlowKind, i64)] {
        match self {
            ClassEntries::Whole(_) => &[],
            ClassEntries::Parts(parts) => parts,
        }
    }
}

impl BookingClass {
    fn is_split(&self) -> bool {
        matches!(self.entries, ClassEntries::Parts(_))
    }

    /// Every entry's flow.
    fn add_flows(&self, mut add: impl FnMut(FlowKind)) {
        match &self.entries {
            ClassEntries::Whole(flow) => add(*flow),
            ClassEntries::Parts(parts) => parts.iter().for_each(|(_, flow, _)| add(*flow)),
        }
    }

    /// Whether `filter` keeps the booking: when one of its entries passes.
    fn kept_by(&self, filter: &BookingFilter) -> bool {
        let mut kept = false;
        self.add_flows(|flow| kept |= keeps(filter, flow, &self.merchant));
        kept
    }

    /// The parts with their flow and borrowed uuid (`Vault::visit_bookings_matching`).
    fn push_entries<'c>(&'c self, entries: &mut Vec<Entry<'c>>) {
        entries.extend(
            self.entries
                .parts()
                .iter()
                .map(|(uuid, flow, cents)| Entry {
                    part_uuid: Some(uuid),
                    flow: *flow,
                    share: *cents,
                }),
        );
    }

    /// The parts with their flow and owned uuid (`Vault::entry_flows`).
    fn owned_entries(&self) -> Vec<(Option<String>, FlowKind, i64)> {
        self.entries
            .parts()
            .iter()
            .map(|(uuid, flow, cents)| (Some(uuid.to_string()), *flow, *cents))
            .collect()
    }

    fn part_flow(&self, uuid: &str) -> Option<FlowKind> {
        self.entries
            .parts()
            .iter()
            .find(|(u, _, _)| &**u == uuid)
            .map(|(_, flow, _)| *flow)
    }

    /// Calls `add` with the flow and share of every entry: a split booking's parts with the
    /// stored amounts, or with the shares of the parts `split_parts` read for a filter that
    /// needs them (`parts_as_stored` false); any other booking once with `share`. Returns
    /// `false` when a read part is missing from the class.
    fn add_shares(
        &self,
        split: Option<&[SplitPart]>,
        share: i64,
        mut add: impl FnMut(FlowKind, i64),
    ) -> bool {
        match (&self.entries, split) {
            (ClassEntries::Whole(flow), _) => {
                add(*flow, share);
                true
            }
            (ClassEntries::Parts(parts), None) => {
                parts.iter().for_each(|(_, flow, cents)| add(*flow, *cents));
                true
            }
            (ClassEntries::Parts(_), Some(parts)) => parts.iter().all(|p| {
                self.part_flow(&p.uuid)
                    .map(|flow| add(flow, p.share))
                    .is_some()
            }),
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
            flow: self.flow,
            running_balances: Vec::new(),
            day_balances: Vec::new(),
            next_cursor: None,
        }
    }
}

/// The displayed name can depend on the *current* category and direction (#3090).
fn security_name<'a>(
    flow: FlowKind,
    enabled: bool,
    key: &str,
    amount: i64,
    path: &str,
    purpose: &'a str,
) -> Option<&'a str> {
    if flow == FlowKind::Investment
        && enabled
        && !key.starts_with("u:")
        && ((amount < 0 && is_imported_security_purchase_category(path))
            || (amount > 0 && is_security_sale_category(path)))
    {
        security_display_name(purpose)
    } else {
        None
    }
}

fn intern(shared: &mut HashSet<Arc<str>>, value: &str) -> Arc<str> {
    if let Some(s) = shared.get(value) {
        return s.clone();
    }
    let s: Arc<str> = value.into();
    shared.insert(s.clone());
    s
}

/// Reuse only recognition, never decisions. Length framing distinguishes field
/// boundaries even for imported text containing NULs. A digest avoids retaining
/// another copy of raw bank text. Reading the inputs on every scan covers sync,
/// restores, row-id reuse and updates made through another connection too.
type TextMap = HashMap<[u8; 32], ClassText>;

fn text_key(counterparty: &str, purpose: &str, booking_text: &str) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for field in [counterparty, purpose, booking_text] {
        hash.update((field.len() as u64).to_le_bytes());
        hash.update(field.as_bytes());
    }
    hash.finalize().into()
}

struct TextCache {
    rules: Arc<MerchantRules>,
    language: crate::i18n::Lang,
    entries: TextMap,
}

struct ClassText {
    used: bool,
    signals: TextSignals,
    kind: MerchantKind,
    merchant: Arc<str>,
    name: Arc<str>,
}

impl ClassText {
    fn read(
        rules: &MerchantRules,
        counterparty: &str,
        purpose: &str,
        booking_text: &str,
        shared: &mut HashSet<Arc<str>>,
    ) -> Self {
        let (info, kind) = rules.for_classification(counterparty, purpose);
        Self {
            used: false,
            signals: text_signals(counterparty, purpose, booking_text),
            kind,
            merchant: intern(shared, &info.key),
            name: intern(shared, &info.name.to_lowercase()),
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
    // Unlike the decisions, text recognition can survive a write.
    texts: Option<TextCache>,
}

impl ListCache {
    /// Discard decisions on every write. Text hits require an exact input digest.
    fn at(&self, stamp: DataStamp) -> MutexGuard<'_, ListCacheState> {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if state.stamp != stamp {
            *state = ListCacheState {
                stamp,
                texts: state.texts.take(),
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

    /// Flow and merchant key of every live booking. Built from just the classification
    /// columns, without allocating display bookings. Reused until a write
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
            "SELECT t.id, t.amount_cents, cat.id, a.kind, t.salary_flag, t.counterparty_iban,
                    t.purpose_code, t.gvc, t.counterparty, t.purpose, t.booking_text
             {LIST_FROM_SQL} WHERE {LIVE_BOOKINGS_SQL}"
        );
        let mut stmt = db.prepare(&sql)?;
        let mut rows = stmt.query([])?;
        let split = Self::split_parts(db, &f)?;
        let mut classes = HashMap::new();
        let mut shared = HashSet::new();
        let mut texts = self
            .list_cache
            .at(stamp)
            .texts
            .take()
            .filter(|t| {
                t.language == finisher.language && Arc::ptr_eq(&t.rules, &finisher.merchants)
            })
            .map(|t| t.entries)
            .unwrap_or_default();
        while let Some(row) = rows.next()? {
            let id: i64 = row.get(0)?;
            let amount: i64 = row.get(1)?;
            let category: Option<i64> = row.get(2)?;
            let field = |i| row.get_ref(i)?.as_str().map_err(rusqlite::Error::from);
            let account = AccountKind::from_str(field(3)?);
            let salary = SalaryInput {
                flag: row.get::<_, Option<i64>>(4)?.map(|v| v != 0),
                iban: field(5)?,
                purpose_code: field(6)?,
                gvc: field(7)?,
                purpose: field(9)?,
                booking_text: field(10)?,
            };
            let counterparty = field(8)?;
            let key = text_key(counterparty, salary.purpose, salary.booking_text);
            let text = texts.entry(key).or_insert_with(|| {
                ClassText::read(
                    &finisher.merchants,
                    counterparty,
                    salary.purpose,
                    salary.booking_text,
                    &mut shared,
                )
            });
            text.used = true;
            let classify = |amount, category: Option<i64>, uuid: &str, salary_part| {
                let role = category
                    .and_then(|c| finisher.category_roles.get(&c))
                    .map(|&(role, _)| role);
                finisher
                    .entry_flow(
                        &salary,
                        text.signals.decide(amount, text.kind, role, account),
                        amount,
                        category,
                        EntryFacts {
                            salary_part,
                            pair: finisher.pair_transfers.get(&id).copied(),
                            loan: finisher.entry_loan(id, uuid),
                        },
                        None,
                    )
                    .0
            };
            let flow = classify(amount, category, "", finisher.salary_parts.contains(&id));
            let entries = if let Some(parts) = split.get(&id) {
                ClassEntries::Parts(
                    parts
                        .iter()
                        .map(|p| {
                            let flow = classify(p.amount_cents, p.category_id, &p.uuid, false);
                            (p.uuid.as_str().into(), flow, p.amount_cents)
                        })
                        .collect(),
                )
            } else if finisher
                .refunds
                .summaries
                .get(&id)
                .is_some_and(|s| s.split_count > 0)
            {
                // A split without a loaded part must never count as a whole (#2345).
                ClassEntries::Parts(Box::default())
            } else {
                ClassEntries::Whole(flow)
            };
            let path = category
                .and_then(|c| finisher.paths.get(&c))
                .map_or("", |v| v.1.as_str());
            let name = security_name(
                flow,
                finisher.merchants.enabled(),
                &text.merchant,
                amount,
                path,
                salary.purpose,
            )
            .map_or_else(
                || text.name.clone(),
                |name| intern(&mut shared, &name.to_lowercase()),
            );
            classes.insert(
                id,
                BookingClass {
                    flow,
                    merchant: text.merchant.clone(),
                    name,
                    entries,
                },
            );
        }
        // Keep only inputs seen in this scan, without a second full map.
        texts.retain(|_, text| std::mem::take(&mut text.used));
        let classes = Arc::new(classes);
        self.list_cache.keep(db, stamp, |s| {
            s.classes = Some(classes.clone());
            s.texts = Some(TextCache {
                language: finisher.language,
                rules: finisher.merchants.clone(),
                entries: texts,
            });
        });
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
    /// that only use them to skip work: building them scans every booking.
    pub(crate) fn cached_booking_classes(
        &self,
        db: &rusqlite::Connection,
    ) -> Option<BookingClasses> {
        let state = self.list_cache.at(self.data_stamp(db));
        state.classes.clone().filter(|_| {
            state
                .texts
                .as_ref()
                .is_some_and(|t| t.language == crate::i18n::current())
        })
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
        if filter.limit > 0 {
            let len = page.transactions.len() as u32;
            let has_more = filter.offset.saturating_add(len) < page.total_count;
            if has_more {
                page.next_cursor = page.transactions.last().map(|b| BookingCursor {
                    booking_date: b.booking_date.clone(),
                    id: b.id,
                });
            }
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
            "{cte}SELECT t.id, t.booking_date, t.account_id, {share_sql}, t.currency {LIST_FROM_SQL} WHERE {where_sql}{order}"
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
        let scope = totals_set(db, filter)?;
        for row in rows {
            let (id, date, account_id, share, currency) = row?;
            let Some(class) = classes.get(&id) else {
                return Ok(None);
            };
            // Sums skip other currencies unless one account is selected (#1049),
            // and only accounts of the totals set (#337) contribute to the sums;
            let counts = scope.counts(account_id, &currency);
            let ours =
                (!f.parts_as_stored).then(|| split.get(&id).map(Vec::as_slice).unwrap_or_default());
            // a split booking: each part with its own flow, kept when one part passes
            let (mut kept_parts, mut kept_cents) = (0, 0);
            if !class.add_shares(ours, share, |flow, share| {
                if keeps(filter, flow, &class.merchant) {
                    kept_parts += 1;
                    kept_cents += share;
                    if counts {
                        sums.add(flow, share);
                    }
                }
            }) {
                return Ok(None);
            }
            if kept_parts == 0 {
                continue;
            }
            if with_rows && kept_parts < class.entries.parts().len() {
                shown.insert(id, kept_cents);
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
    pub(super) fn list_page_full(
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
        let scope = totals_set(db, filter)?;
        self.visit_bookings(db, filter, |parts, mut t| {
            // `parts`: the booking's entries with their flow and share (the full amount, or
            // with a category filter only the split parts of that category; #1662). Whether
            // they enter the sums is `scope`'s (#337, #1049) — the booking itself always
            // stays in the list and in the counts.
            if scope.counts(t.account_id, &t.currency) {
                for e in parts {
                    sums.add(e.flow, e.share);
                }
            }
            // Only the page is kept. `whole_days` adds the rest of its last day:
            // sorted by day, it follows directly.
            let in_page = (start..end).contains(&total)
                || (filter.whole_days
                    && txs.last().is_some_and(|l| l.booking_date == t.booking_date));
            if in_page {
                if parts.len() < t.split_count as usize {
                    let cents: i64 = parts.iter().map(|e| e.share).sum();
                    t.shown_cents = (cents != t.amount_cents).then_some(cents);
                }
                txs.push(t);
            }
            total += 1;
        })?;
        // only the returned page carries its tags
        attach_tags(db, &mut txs)?;
        attach_split_categories(db, &mut txs, None)?;
        Ok(sums.page(txs, total as u32))
    }
}

/// The accounts whose bookings enter the sums (#337). Behind `BookingFilter.respect_in_total`:
/// every account for a proof context (the default). An explicit `account_ids`
/// selection narrows the set — an empty result means "none" (zero sums),
/// never "all accounts".
fn totals_set(db: &rusqlite::Connection, filter: &BookingFilter) -> Result<SumsScope, CoreError> {
    if !filter.respect_in_total {
        return Ok(SumsScope::every_booking(filter.account_ids.len()));
    }
    let allowed = crate::user_groups::total_account_ids(db)?;
    let accounts = if filter.account_ids.is_empty() {
        allowed
    } else {
        let want: HashSet<i64> = filter.account_ids.iter().copied().collect();
        allowed.intersection(&want).copied().collect()
    };
    Ok(SumsScope {
        accounts: Some(accounts),
        account_count: filter.account_ids.len(),
    })
}

/// `SumsScope` over the whole total set, not narrowed by a selection (`cashflow_by_period`,
/// the dashboard).
pub(crate) fn sums_over_totals(
    db: &rusqlite::Connection,
    account_count: usize,
) -> Result<SumsScope, CoreError> {
    Ok(SumsScope {
        accounts: Some(crate::user_groups::total_account_ids(db)?),
        account_count,
    })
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
        if category_id.is_some() && crate::planning::is_split(&db, transaction_id)? {
            return Err(CoreError::invalid(tr(
                "Die Buchung ist aufgeteilt; ihre Teile haben eigene Kategorien. Entfernen Sie die Aufteilung, um ihr eine Kategorie zu geben.",
            )));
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

    /// Count according to the same selection as the actual CSV.
    pub fn count_booking_csv(
        &self,
        request: crate::export::BookingCsvRequest,
    ) -> Result<u32, CoreError> {
        let db = self.db()?;
        let mut count = 0usize;
        self.visit_booking_csv(&db, &request, None, |_| count += 1)?;
        Ok(count as u32)
    }

    /// Renders the standard booking CSV from one vault snapshot.
    pub fn export_booking_csv(
        &self,
        request: crate::export::BookingCsvRequest,
    ) -> Result<crate::export::BookingCsvFile, CoreError> {
        let db = self.db()?;
        let parts_filtered = request.filter.category_id.is_some()
            || request.filter.uncategorized_only
            || request.filter.scope != BookingScope::All
            || narrows_by_tags(&request.filter);
        let mut matching = parts_filtered.then(HashSet::new);
        let mut bookings = Vec::new();
        self.visit_booking_csv(&db, &request, matching.as_mut(), |booking| {
            bookings.push(booking)
        })?;
        if request.columns.tags {
            attach_tags(&db, &mut bookings)?;
        }
        attach_matching_split_parts(&db, &mut bookings, None, matching.as_ref())?;
        let balances = if request.columns.running_balance || request.columns.daily_balance {
            super::balances::page_balances(&db, &request.filter.account_ids, &bookings)?
        } else {
            Default::default()
        };
        let mut account_ids = HashSet::new();
        if request.current_balance {
            account_ids.extend(bookings.iter().map(|b| b.account_id));
            if account_ids.is_empty() {
                account_ids.extend(request.filter.account_ids.iter().copied());
            }
        }
        let mut lines = Vec::new();
        if !account_ids.is_empty() {
            lines.extend(
                Self::list_accounts_locked(&db)?
                    .into_iter()
                    .filter(|a| account_ids.contains(&a.id))
                    .map(|a| crate::export::ExportCsvBalanceLine {
                        name: a.name,
                        balance_cents: a.balance_cents,
                        currency: a.currency,
                        date: a.balance_date,
                    }),
            );
        }
        let banks = if request.columns.bank {
            // `bank_name`, else the connection name (mirrors the sidebar's bank grouping).
            let mut banks = HashMap::new();
            let mut stmt = db.prepare(
                "SELECT a.id, a.bank_name, IFNULL(c.display_name, '') FROM accounts a
                 LEFT JOIN bank_connections c
                    ON c.id = a.connection_id AND c.deleted_ms IS NULL
                 WHERE a.deleted_ms IS NULL",
            )?;
            let rows = stmt.query_map([], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                ))
            })?;
            for entry in rows {
                let (id, bank_name, display_name) = entry?;
                let bank = bank_name.trim();
                banks.insert(
                    id,
                    if bank.is_empty() {
                        display_name.trim().to_string()
                    } else {
                        bank.to_string()
                    },
                );
            }
            banks
        } else {
            HashMap::new()
        };
        Ok(crate::export::render_booking_csv(
            bookings, &request, balances, lines, banks,
        ))
    }

    /// Exports all bookings matching `filter` with the standard CSV's IBAN and tag columns.
    pub fn export_bookings_csv(&self, filter: BookingFilter) -> Result<String, CoreError> {
        self.export_booking_csv(crate::export::BookingCsvRequest {
            filter,
            columns: crate::export::ExportCsvColumns {
                category: true,
                iban: true,
                tags: true,
                ..Default::default()
            },
            ..Default::default()
        })
        .map(|file| file.text)
    }
}

impl Vault {
    /// [`Self::booking_kpi_shares_for_filter`] under a lock the caller holds.
    pub(crate) fn kpi_shares_locked(
        &self,
        db: &rusqlite::Connection,
        ids: &[i64],
        filter: BookingFilter,
    ) -> Result<Vec<BookingKpiShare>, CoreError> {
        if ids.is_empty() {
            return Ok(Vec::new());
        }
        // keep part-narrowing filters (including `account_ids` for loan-linked split parts #2345)
        let narrowed = BookingFilter {
            account_ids: filter.account_ids,
            category_id: filter.category_id,
            include_subcategories: filter.include_subcategories,
            uncategorized_only: filter.uncategorized_only,
            scope: filter.scope,
            // tags narrow the parts of a split booking too (#2773)
            tag_ids: filter.tag_ids,
            untagged_only: filter.untagged_only,
            respect_in_total: false,
            ..Default::default()
        };
        let mut f = self.filter_sql(db, &narrowed)?;
        f.where_sql
            .push_str(&format!(" AND t.id IN ({})", sql_int_list(ids)));
        let mut out = Vec::new();
        self.visit_bookings_matching(db, &narrowed, &f, None, |parts, t| {
            let mut sums = PageSums::default();
            for entry in parts {
                sums.add(entry.flow, entry.share);
            }
            out.push(BookingKpiShare {
                booking_id: t.id,
                currency: if t.currency.is_empty() {
                    "EUR".into()
                } else {
                    t.currency.to_uppercase()
                },
                income_cents: sums.income,
                expense_cents: sums.expense,
            });
        })?;
        Ok(out)
    }
}

impl Vault {
    fn visit_booking_csv(
        &self,
        db: &rusqlite::Connection,
        request: &crate::export::BookingCsvRequest,
        matching: Option<&mut HashSet<String>>,
        mut visit: impl FnMut(Booking),
    ) -> Result<(), CoreError> {
        let mut filter = request.filter.clone();
        let ids = request.booking_ids.as_deref();
        if ids.is_some_and(<[i64]>::is_empty)
            || (request.direction != BookingDirection::All
                && filter.direction != BookingDirection::All
                && filter.direction != request.direction)
        {
            return Ok(());
        }
        if request.direction != BookingDirection::All {
            filter.direction = request.direction;
        }
        let mut sql = self.filter_sql(db, &filter)?;
        if let Some(ids) = ids {
            let ids = sql_int_list(ids);
            sql.where_sql.push_str(&format!(" AND t.id IN ({ids})"));
            sql.part_condition
                .push_str(&format!(" AND sp.transaction_id IN ({ids})"));
        }
        self.visit_bookings_matching(db, &filter, &sql, matching, |_, booking| visit(booking))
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
    fn a_cursor_walk_matches_the_full_list() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        for whole_days in [false, true] {
            let mut walked = Vec::new();
            let mut cursor = None;
            let mut pages = 0;
            loop {
                let page = v
                    .list_transactions(BookingFilter {
                        limit: 5,
                        cursor: cursor.clone(),
                        whole_days,
                        ..Default::default()
                    })
                    .unwrap();
                let last = page.transactions.last().map(|b| BookingCursor {
                    booking_date: b.booking_date.clone(),
                    id: b.id,
                });
                if page.next_cursor.is_some() {
                    assert_eq!(page.next_cursor, last);
                }
                walked.extend(page.transactions);
                pages += 1;
                if page.next_cursor.is_none() || pages > all.total_count {
                    assert!(page.next_cursor.is_none(), "final page ends the walk");
                    break;
                }
                cursor = page.next_cursor;
            }
            assert_eq!(debug(&walked), debug(&all.transactions));
        }
        let err = v
            .list_transactions(BookingFilter {
                limit: 5,
                offset: 1,
                cursor: Some(BookingCursor {
                    booking_date: "2026-01-01".into(),
                    id: 1,
                }),
                ..Default::default()
            })
            .unwrap_err();
        assert!(matches!(err, CoreError::InvalidInput { .. }));
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn a_cursor_page_that_ends_the_list_carries_no_cursor() {
        let (v, p) = demo();
        let all = v.list_transactions(BookingFilter::default()).unwrap();
        let first = v
            .list_transactions(BookingFilter {
                limit: 5,
                ..Default::default()
            })
            .unwrap();
        // exactly the rest of the list: a full page, but nothing after it
        let rest = v
            .list_transactions(BookingFilter {
                limit: all.total_count - 5,
                cursor: first.next_cursor,
                ..Default::default()
            })
            .unwrap();
        assert_eq!(rest.transactions.len() as u32, all.total_count - 5);
        assert!(rest.next_cursor.is_none());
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

    /// #2710: the inspector and sheets re-read the bookings they hold right after a
    /// write. Each comes back like its list row at the new state (category, note, tags,
    /// split parts); an unknown id is left out.
    #[test]
    fn list_bookings_by_ids_reads_held_bookings_at_the_new_state() {
        let (v, p) = demo();
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        // a pending demo booking cannot be split, so pick a booked one
        let split = all[1..].iter().find(|t| !t.is_pending).unwrap();
        let (a, b) = (all[0].id, split.id);
        let tag = v.create_tag("Urlaub".into(), String::new()).unwrap();
        v.update_transaction_note(a, "neu".into()).unwrap();
        v.set_booking_tags(a, vec![tag.id]).unwrap();
        let half = split.amount_cents / 2;
        let part = |amount_cents| TransactionSplitInput {
            uuid: None,
            category_id: None,
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(b, vec![part(half), part(split.amount_cents - half)])
            .unwrap();

        let category = v.list_categories(None, None).unwrap()[3].id;
        v.set_transaction_category(a, Some(category)).unwrap();

        let held = v.list_bookings_by_ids(vec![b, 9_999_999, a]).unwrap();
        // the whole list and a page as the apps load it (the light path)
        for limit in [0, 50] {
            let listed: Vec<Booking> = v
                .list_transactions(BookingFilter {
                    limit,
                    ..Default::default()
                })
                .unwrap()
                .transactions
                .into_iter()
                .filter(|t| t.id == a || t.id == b)
                .collect();
            assert_eq!(debug(&held), debug(&listed), "limit {limit}");
        }
        assert_eq!(held[0].category_id, Some(category));
        assert_eq!(held[0].note, "neu");
        assert_eq!(
            held[0].tags.iter().map(|t| t.id).collect::<Vec<_>>(),
            [tag.id]
        );
        assert_eq!(held[1].parts.len(), 2);
        assert!(v.list_bookings_by_ids(vec![]).unwrap().is_empty());
        let _ = std::fs::remove_file(p);
    }

    /// #2710: a held booking is found by its id after its date changed (a manual booking,
    /// edited here or on another device), and is left out once it or its account is deleted,
    /// so the app sees it is gone.
    #[test]
    fn list_bookings_by_ids_follows_date_changes_and_deletions() {
        let (v, p) = demo();
        let account = v
            .create_offline_account("Bar".into(), AccountKind::Cash, "EUR".into(), 0)
            .unwrap();
        let setup = |date: &str| crate::offline::ManualBookingSetup {
            booking_date: date.into(),
            amount_cents: -500,
            counterparty: "Bäckerei".into(),
            purpose: String::new(),
            category_id: None,
            note: String::new(),
        };
        let kept = v
            .save_manual_booking(account, None, setup("2026-01-01"))
            .unwrap();
        let deleted = v
            .save_manual_booking(account, None, setup("2026-01-02"))
            .unwrap();
        let ids = |ids: Vec<i64>| -> Vec<i64> {
            v.list_bookings_by_ids(ids)
                .unwrap()
                .iter()
                .map(|b| b.id)
                .collect()
        };

        v.save_manual_booking(account, Some(kept), setup("2026-02-01"))
            .unwrap();
        let moved = v.list_bookings_by_ids(vec![kept]).unwrap();
        assert_eq!(moved[0].booking_date, "2026-02-01");

        v.delete_manual_booking(deleted).unwrap();
        assert_eq!(ids(vec![kept, deleted]), [kept]);

        // archived accounts stay readable; only deleting the account drops its bookings
        v.set_account_archived(account, true).unwrap();
        assert_eq!(ids(vec![kept]), [kept]);
        v.delete_account(account).unwrap();
        assert!(ids(vec![kept]).is_empty());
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
    fn loan_view_skips_referencing_bookings_when_the_loan_has_its_own() {
        // #1783: a loan whose bank delivers its own bookings must not also list the
        // other account's debit of the same payment
        let (v, p) = demo();
        let accounts = v.list_accounts().unwrap();
        let id = |name: &str| accounts.iter().find(|a| a.name == name).unwrap().id;
        let (checking, loan) = (id("Musterbank Girokonto"), id("Immobilien-Darlehen"));
        let filter = BookingFilter {
            account_ids: vec![loan],
            ..Default::default()
        };
        // without own bookings the loan shows the Girokonto's instalments
        let before = v.list_transactions(filter.clone()).unwrap();
        assert!(before.transactions.iter().any(|b| b.account_id == checking));

        v.db()
            .unwrap()
            .execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, purpose)
                 VALUES (?1, 'own-1', '2024-03-01', 1200_00, 'Musterbank', 'Rate')",
                [loan],
            )
            .unwrap();
        let after = v.list_transactions(filter.clone()).unwrap();
        assert_eq!(after.total_count, 1);
        assert!(after.transactions.iter().all(|b| b.account_id == loan));
        assert_eq!(v.count_transactions(filter).unwrap(), after.total_count);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn uncategorized_archive_filter_checks_the_loan_match_owner() {
        let (v, p) = demo();
        let accounts = v.list_accounts().unwrap();
        let id = |name: &str| accounts.iter().find(|a| a.name == name).unwrap().id;
        let (checking, loan) = (id("Musterbank Girokonto"), id("Immobilien-Darlehen"));
        let mut filter = BookingFilter {
            account_ids: vec![loan],
            ..Default::default()
        };
        let loan_page = v.list_transactions(filter.clone()).unwrap();
        let installment = loan_page
            .transactions
            .iter()
            .find(|b| b.account_id == checking)
            .unwrap();
        v.set_transaction_category(installment.id, None).unwrap();
        v.set_account_archived(checking, true).unwrap();

        filter.uncategorized_only = true;
        let included = v.list_transactions(filter.clone()).unwrap();
        assert!(included.transactions.iter().any(|b| b.id == installment.id));

        filter.exclude_archived_accounts = true;
        let hidden = v.list_transactions(filter.clone()).unwrap();
        assert!(hidden.transactions.iter().all(|b| b.account_id != checking));
        assert!(hidden.total_count < included.total_count);
        assert_eq!(v.count_transactions(filter).unwrap(), hidden.total_count);
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn archived_export_keeps_only_explicitly_selected_archived_owners() {
        let (v, p) = demo();
        let accounts = v.list_accounts().unwrap();
        let id = |name: &str| accounts.iter().find(|a| a.name == name).unwrap().id;
        let checking = id("Musterbank Girokonto");
        let card = id("Visa Gold Kreditkarte");
        let loan = id("Immobilien-Darlehen");
        v.set_account_archived(checking, true).unwrap();
        v.set_account_archived(card, true).unwrap();

        // The loan also matches instalments owned by the unselected checking account.
        let mut filter = BookingFilter {
            account_ids: vec![loan, card],
            ..Default::default()
        };
        let all = v.list_transactions(filter.clone()).unwrap();
        assert!(all.transactions.iter().any(|b| b.account_id == checking));
        let selected = all
            .transactions
            .iter()
            .filter(|b| b.account_id == card)
            .count();
        assert!(selected > 0);

        filter.exclude_archived_accounts = true;
        let page = v.list_transactions(filter.clone()).unwrap();
        assert_eq!(
            page.transactions
                .iter()
                .filter(|b| b.account_id == card)
                .count(),
            selected
        );
        assert!(page.transactions.iter().all(|b| b.account_id != checking));
        assert_eq!(v.count_transactions(filter).unwrap(), page.total_count);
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

    /// The search finds a split booking by a part's category name or part note (#2885).
    #[test]
    fn search_finds_a_split_booking_by_its_parts() {
        let (v, p) = demo();
        let search = |q: &str| {
            v.list_transactions(BookingFilter {
                search: Some(q.into()),
                ..Default::default()
            })
            .unwrap()
        };
        let new_category = |name: &str| {
            v.create_category(name.into(), None, String::new(), String::new())
                .unwrap()
        };
        let cat_split = new_category("Nashornkategorie");
        let cat_own = new_category("Flusspferdkategorie");
        let all = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions;
        // the newest booked purchase, and another one beside it
        let booked = all
            .iter()
            .filter(|b| !b.is_pending && b.amount_cents < -1000 && b.split_count == 0)
            .take(2)
            .collect::<Vec<_>>();
        let (split, plain) = (booked[0].id, booked[1].id);
        let amount = booked[0].amount_cents;
        assert_ne!(split, plain);
        let part = |category_id, note: &str, amount_cents| TransactionSplitInput {
            uuid: None,
            category_id,
            amount_cents,
            note: note.into(),
        };
        v.set_transaction_splits(
            split,
            vec![
                part(Some(cat_split), "", amount / 2),
                part(None, "Leopardenbuchung", amount - amount / 2),
            ],
        )
        .unwrap();
        // the split booking lost its own category; the plain one keeps its own category and note
        v.set_transaction_category(plain, Some(cat_own)).unwrap();
        v.update_transaction_note(plain, "Gepardbuchung".into())
            .unwrap();

        let ids = |hits: &crate::models::BookingPage| {
            hits.transactions.iter().map(|t| t.id).collect::<Vec<_>>()
        };
        assert_eq!(ids(&search("nashornkategorie")), vec![split]);
        assert_eq!(ids(&search("leopardenbuchung")), vec![split]);
        // both terms, one in a part category and one in a part note
        assert_eq!(
            ids(&search("Nashornkategorie Leopardenbuchung")),
            vec![split]
        );
        // all terms must hit the same booking: one in each of two bookings finds neither
        assert_eq!(
            search("Flusspferdkategorie Leopardenbuchung").total_count,
            0
        );
        // an unsplit booking keeps matching by its own category and note
        assert_eq!(ids(&search("flusspferdkategorie")), vec![plain]);
        assert_eq!(ids(&search("gepardbuchung")), vec![plain]);
        assert_eq!(search("zebrapinguin").total_count, 0);
        // a part still naming a category that is deleted (merged from another device
        // after the deletion): the name finds nothing any more, the part's note still does
        v.db()
            .unwrap()
            .execute(
                "UPDATE categories SET deleted_ms = 1 WHERE id = ?1",
                [cat_split],
            )
            .unwrap();
        assert_eq!(search("nashornkategorie").total_count, 0);
        assert_eq!(ids(&search("leopardenbuchung")), vec![split]);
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

    /// Income roles as the update or an import gives them (#931): earning categories
    /// without a role become `Income`.
    fn seed_income(v: &Vault) {
        Vault::seed_income_roles(&v.db().unwrap(), None).unwrap();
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

    fn transfer_reason_of(v: &Vault, id: i64) -> Option<TransferReason> {
        v.list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| b.id == id)
            .unwrap()
            .transfer_reason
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
        seed_income(&v);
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
        assert_eq!(
            transfer_reason_of(&v, ids[0]),
            Some(TransferReason::OwnAccount)
        );
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 0);
        assert_eq!(page.flow.income_cents, 0);
    }

    /// #2211 pilot: the reason names the mechanism, not the words on screen. Renaming a
    /// category that carries the neutral role must change neither the flow nor the reason —
    /// so every front end can render `NeutralCategory` without reading the category's name.
    #[test]
    fn renamed_neutral_category_keeps_flow_and_reason() {
        let (_d, v, ids) = vault_with(&[("Papa", 500_00, "x", Some("Umbuchung"))]);
        let cat = v
            .list_categories(None, None)
            .unwrap()
            .into_iter()
            .find(|c| c.name == "Umbuchung")
            .unwrap();
        v.set_category_role(cat.id, Some(CategoryRole::Neutral))
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        assert_eq!(
            transfer_reason_of(&v, ids[0]),
            Some(TransferReason::NeutralCategory)
        );
        v.db()
            .unwrap()
            .execute(
                "UPDATE categories SET name = 'Hin und Her' WHERE id = ?1",
                rusqlite::params![cat.id],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        assert_eq!(
            transfer_reason_of(&v, ids[0]),
            Some(TransferReason::NeutralCategory)
        );
    }

    /// A foreign IBAN and no category: only the booking's words make it a transfer, and that
    /// mechanism is what the front end gets to render.
    #[test]
    fn transfer_wording_alone_reports_a_text_hint() {
        let (_d, v, ids) = vault_with(&[("Vermieter", -900_00, "Umbuchung Miete", None)]);
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = 'DE75512108001245126199' \
                 WHERE id = ?1",
                rusqlite::params![ids[0]],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        assert_eq!(
            transfer_reason_of(&v, ids[0]),
            Some(TransferReason::TextHint)
        );
    }

    /// comdirect books the tax on the advance lump sum with neither counterparty nor booking
    /// text (#3088): it belongs to the investment. A distribution from the same fund stays
    /// income.
    #[test]
    fn comdirect_advance_lump_sum_tax_is_an_investment() {
        let (_d, v, ids) = vault_with(&[
            (
                "",
                -12_34,
                "Steuerbelastung auf Vorabpauschale gem. § 18 InvStG Depotbestand: 10,000 \
                 MUSTERF.MSCI WORLD U.ETF A0B1C2 EUR 12,34",
                None,
            ),
            (
                "",
                56_78,
                "ERTRAEGNISGUTSCHRIFT VOM 15.01.26 DEPOTBESTAND: 10,000 \
                 MUSTERF.MSCI WORLD U.ETF A0B1C2 USD 6,000000",
                None,
            ),
        ]);
        // comdirect names no IBAN; the helper's own one would read as a transfer.
        v.db()
            .unwrap()
            .execute("UPDATE transactions SET counterparty_iban = ''", [])
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Income);
    }

    /// "Kreditkartenabrechnung" is a transfer for a different reason than "Umbuchung": the
    /// settled card. The variants stay apart so the UI can say which one it is.
    #[test]
    fn card_settlement_reports_its_own_reason() {
        let (_d, v, ids) = vault_with(&[("Visa", -1200_00, "Kreditkartenabrechnung 12/26", None)]);
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = 'DE75512108001245126199' \
                 WHERE id = ?1",
                rusqlite::params![ids[0]],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Transfer);
        assert_eq!(
            transfer_reason_of(&v, ids[0]),
            Some(TransferReason::CardSettlement)
        );
    }

    /// comdirect names its Visa settlement without "Kreditkartenabrechnung" (#3086): the
    /// credit on the card and the debit on the current account are both transfers, or
    /// every card purchase counts twice. A fuel card's "Kartenabrechnung" stays spending,
    /// also when the counterparty field happens to say "Visa".
    #[test]
    fn comdirect_visa_settlement_is_a_card_settlement() {
        let (_d, v, ids) = vault_with(&[
            ("Visa-Kartenabrechnung", 100_00, "", None),
            ("", -100_00, "Summe Monatsabrechnung Visa-Karte 1234", None),
            ("", -90_00, "SUMME MONATSABRECHNUNG VISA 1234", None),
            ("Visa", -80_00, "Kartenabrechnung Tankkarte 11/26", None),
        ]);
        // The settlement legs name no IBAN, so only their words can tell.
        v.db()
            .unwrap()
            .execute("UPDATE transactions SET counterparty_iban = ''", [])
            .unwrap();
        for id in &ids[..3] {
            assert_eq!(flow_of(&v, *id), FlowKind::Transfer);
            assert_eq!(
                transfer_reason_of(&v, *id),
                Some(TransferReason::CardSettlement)
            );
        }
        assert_eq!(flow_of(&v, ids[3]), FlowKind::Consumption);
    }

    /// comdirect sends a securities purchase or sale with neither counterparty nor booking
    /// text, the purpose only the abbreviated name, WKN and ISIN (#3089): both are
    /// investments, not consumption and income.
    #[test]
    fn comdirect_security_trade_is_an_investment() {
        let (_d, v, ids) = vault_with(&[
            (
                "",
                -500_00,
                "MUSTERF.MSCI WORLD U.ETF WPKNR: A0B1C2 ISIN: IE00B0000000",
                None,
            ),
            (
                "",
                750_00,
                "MUSTERF.MSCI WORLD U.ETF WPKNR: A0B1C2 ISIN: IE00B0000000",
                None,
            ),
        ]);
        v.db()
            .unwrap()
            .execute("UPDATE transactions SET counterparty_iban = ''", [])
            .unwrap();
        for id in ids {
            assert_eq!(flow_of(&v, id), FlowKind::Investment);
        }
    }

    fn set_role(v: &Vault, name: &str, role: CategoryRole) {
        let id = v
            .list_categories(None, None)
            .unwrap()
            .into_iter()
            .find(|c| c.name == name)
            .unwrap()
            .id;
        v.set_category_role(id, Some(role)).unwrap();
    }

    /// ADR 0003 rule 1: money into a Consumption category is a refund and lowers the
    /// spending; money without a category stays income.
    #[test]
    fn refund_into_a_consumption_category_lowers_spending() {
        let (_d, v, ids) = vault_with(&[
            ("Shop", -100_00, "Kauf", Some("Haushalt")),
            ("Shop", 30_00, "Gutschrift", Some("Haushalt")),
            ("Firma", 50_00, "Honorar", None),
        ]);
        // from a stranger, not the own account `vault_with` gives every booking
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = '' WHERE id = ?1",
                [ids[2]],
            )
            .unwrap();
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Consumption);
        assert_eq!(flow_of(&v, ids[2]), FlowKind::Income);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!((page.income_cents, page.expense_cents), (50_00, -70_00));
        let f = v.selection_flow(vec![], None, None).unwrap();
        assert_eq!(f.income_cents, 50_00);
    }

    /// The KPI share of an explicit selection follows the tiles, not the sign (ADR 0003): a
    /// refund in a `Consumption` category is spending, money out of an `Income` category
    /// lowers the income, a salary in a `Consumption` category lowers the spending, and other
    /// currencies are kept apart.
    #[test]
    fn kpi_shares_follow_the_role_not_the_sign() {
        let (_d, v, ids) = vault_with(&[
            ("Shop", -100_00, "Kauf", Some("Haushalt")),
            ("Shop", 30_00, "Gutschrift", Some("Haushalt")),
            ("Kunde", 1000_00, "Honorar", Some("Nebenjob")),
            ("Kunde", -200_00, "Rückzahlung", Some("Nebenjob")),
            ("Arbeitgeber", 3000_00, "Lohn und Gehalt", Some("Haushalt")),
            ("Shop", -50_00, "Kauf", Some("Haushalt")),
        ]);
        set_role(&v, "Nebenjob", CategoryRole::Income);
        for (id, sql) in [
            (
                ids[4],
                "UPDATE transactions SET counterparty_iban = '' WHERE id = ?1",
            ),
            (
                ids[5],
                "UPDATE transactions SET currency = 'usd' WHERE id = ?1",
            ),
        ] {
            v.db().unwrap().execute(sql, [id]).unwrap();
        }
        let salary = v
            .list_transactions(BookingFilter::default())
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| b.id == ids[4])
            .unwrap();
        assert!(salary.is_salary && salary.flow == FlowKind::Consumption);
        // the same id twice and a gone id change nothing
        let shares = v
            .booking_kpi_shares(vec![
                ids[0], ids[0], 99_999, ids[1], ids[2], ids[3], ids[4], ids[5],
            ])
            .unwrap();
        assert_eq!(shares.len(), 6);
        let share = |i: usize| {
            let s = &shares.iter().find(|s| s.booking_id == ids[i]).unwrap();
            (s.currency.as_str(), s.income_cents, s.expense_cents)
        };
        assert_eq!(share(0), ("EUR", 0, -100_00));
        assert_eq!(share(1), ("EUR", 0, 30_00));
        assert_eq!(share(2), ("EUR", 1000_00, 0));
        assert_eq!(share(3), ("EUR", -200_00, 0));
        // money into a `Consumption` category is a refund, whatever the text says (review of #2738)
        assert_eq!(share(4), ("EUR", 0, 3000_00));
        assert_eq!(share(5), ("USD", 0, -50_00));
        // the EUR tiles over all accounts add up to the same
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!((page.income_cents, page.expense_cents), (800_00, 2930_00));
        assert!(v.booking_kpi_shares(vec![]).unwrap().is_empty());
    }

    /// #1662: filtered printouts narrow a split booking to the matching parts; `booking_kpi_shares_for_filter`
    /// returns the income/expense shares of those parts only while preserving category roles.
    #[test]
    fn booking_kpi_shares_for_filter_narrows_split_parts() {
        let (_d, v, ids) = vault_with(&[("Supermarkt", -150_00, "Einkauf", None)]);
        let cat_a = v
            .create_category("Lebensmittel".into(), None, String::new(), String::new())
            .unwrap();
        let cat_b = v
            .create_category("Haushalt".into(), None, String::new(), String::new())
            .unwrap();
        v.set_transaction_splits(
            ids[0],
            vec![
                TransactionSplitInput {
                    uuid: None,
                    category_id: Some(cat_a),
                    amount_cents: -50_00,
                    note: String::new(),
                },
                TransactionSplitInput {
                    uuid: None,
                    category_id: Some(cat_b),
                    amount_cents: -100_00,
                    note: String::new(),
                },
            ],
        )
        .unwrap();

        let whole = v.booking_kpi_shares(vec![ids[0]]).unwrap();
        assert_eq!(whole.len(), 1);
        assert_eq!(
            (whole[0].income_cents, whole[0].expense_cents),
            (0, -150_00)
        );

        let filtered_a = v
            .booking_kpi_shares_for_filter(
                vec![ids[0]],
                BookingFilter {
                    category_id: Some(cat_a),
                    include_subcategories: true,
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(filtered_a.len(), 1);
        assert_eq!(
            (filtered_a[0].income_cents, filtered_a[0].expense_cents),
            (0, -50_00)
        );

        let filtered_b = v
            .booking_kpi_shares_for_filter(
                vec![ids[0]],
                BookingFilter {
                    category_id: Some(cat_b),
                    include_subcategories: true,
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(filtered_b.len(), 1);
        assert_eq!(
            (filtered_b[0].income_cents, filtered_b[0].expense_cents),
            (0, -100_00)
        );

        // Loan view (#2345): linking part A to a manual loan narrows the loan account's
        // KPI share to part A only (-50_00, not whole -150_00 including part B).
        let loan_id = v
            .create_manual_loan(crate::loans::LoanSetup {
                name: "Testkredit".into(),
                original_cents: Some(10_000_00),
                anchor_date: "2024-01-01".into(),
                anchor_balance_cents: 5_000_00,
                interest_rate_ppm: None,
                match_expr: String::new(),
            })
            .unwrap();
        let parts = v.list_transaction_splits(ids[0]).unwrap();
        v.set_split_part_loan(ids[0], parts[0].uuid.clone(), Some(loan_id))
            .unwrap();
        let filtered_loan = v
            .booking_kpi_shares_for_filter(
                vec![ids[0]],
                BookingFilter {
                    account_ids: vec![loan_id],
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(filtered_loan.len(), 1);
        assert_eq!(
            (
                filtered_loan[0].income_cents,
                filtered_loan[0].expense_cents
            ),
            (0, -50_00)
        );
    }

    /// ADR 0003 rule 2: money out of an Income or Salary category lowers the income;
    /// rule 4: the role beats the transfer wording of the booking text.
    #[test]
    fn money_out_of_an_income_category_lowers_income() {
        for role in [CategoryRole::Income, CategoryRole::Salary] {
            let (_d, v, ids) = vault_with(&[
                ("Kunde", 1000_00, "Honorar", Some("Nebenjob")),
                ("Kunde", -200_00, "Rückzahlung", Some("Nebenjob")),
                ("Kunde", -50_00, "Gutschrift storniert", Some("Nebenjob")),
            ]);
            set_role(&v, "Nebenjob", role);
            v.db()
                .unwrap()
                .execute(
                    "UPDATE transactions SET booking_text = 'Umbuchung' WHERE id = ?1",
                    [ids[2]],
                )
                .unwrap();
            for id in &ids {
                assert_eq!(flow_of(&v, *id), FlowKind::Income, "{role:?}");
            }
            let page = v.list_transactions(BookingFilter::default()).unwrap();
            assert_eq!((page.income_cents, page.expense_cents), (750_00, 0));
        }
    }

    /// ADR 0003 rule 3: money into a Salary category is salary, unless the booking is
    /// marked as not salary; money out of it is no salary.
    #[test]
    fn salary_category_marks_its_inflows_as_salary() {
        let (_d, v, ids) = vault_with(&[
            ("Arbeitgeber", 3000_00, "Abrechnung 11", Some("Lohn")),
            (
                "Arbeitgeber",
                100_00,
                "Abrechnung 11 Nachzahlung",
                Some("Lohn"),
            ),
            (
                "Arbeitgeber",
                -40_00,
                "Abrechnung 11 Korrektur",
                Some("Lohn"),
            ),
            ("Arbeitgeber", 200_00, "Abrechnung 11", Some("Sonstiges")),
        ]);
        let is_salary = |id: i64| {
            v.list_transactions(BookingFilter::default())
                .unwrap()
                .transactions
                .into_iter()
                .find(|b| b.id == id)
                .unwrap()
                .is_salary
        };
        assert!(!is_salary(ids[0]));
        set_role(&v, "Lohn", CategoryRole::Salary);
        v.set_booking_salary_flag(ids[1], Some(false)).unwrap();
        assert!(is_salary(ids[0]));
        assert!(!is_salary(ids[1]));
        assert_eq!(flow_of(&v, ids[1]), FlowKind::Income);
        assert!(!is_salary(ids[2]));
        assert!(!is_salary(ids[3]));
    }

    /// A salary with transfer wording follows the role of its category (ADR 0003 rule 1):
    /// income in a Salary category, a refund in a Consumption one, a transfer in a Neutral
    /// one; it stays salary in all three. Without a category it stays income.
    #[test]
    fn salary_with_transfer_wording_follows_its_category() {
        let (_d, v, ids) = vault_with(&[
            ("Arbeitgeber", 3000_00, "Lohn 11", Some("Lohn")),
            ("Arbeitgeber", 3000_00, "Lohn 11", Some("Haushalt")),
            ("Arbeitgeber", 3000_00, "Lohn 11", Some("Durchlauf")),
            ("Arbeitgeber", 3000_00, "Lohn 11", None),
        ]);
        set_role(&v, "Lohn", CategoryRole::Salary);
        set_role(&v, "Durchlauf", CategoryRole::Neutral);
        let db = v.db().unwrap();
        db.execute(
            "UPDATE transactions SET booking_text = 'Übertrag / Überweisung', counterparty_iban = ''",
            [],
        )
        .unwrap();
        drop(db);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        let booking = |id: i64| page.transactions.iter().find(|b| b.id == id).unwrap();
        let flows: Vec<FlowKind> = ids.iter().map(|id| booking(*id).flow).collect();
        assert_eq!(
            flows,
            [
                FlowKind::Income,
                FlowKind::Consumption,
                FlowKind::Transfer,
                FlowKind::Income
            ]
        );
        assert!(ids.iter().all(|id| booking(*id).is_salary));
    }

    /// A split booking with a part paid into a Salary category is salary.
    #[test]
    fn split_part_into_a_salary_category_is_salary() {
        let (_d, v, ids) = vault_with(&[("Arbeitgeber", 3000_00, "Abrechnung 11", None)]);
        let cat = |name: &str| {
            v.create_category(name.into(), None, "tag".into(), "".into())
                .unwrap()
        };
        let (pay, bonus) = (cat("Lohn"), cat("Bonus"));
        v.set_category_role(pay, Some(CategoryRole::Salary))
            .unwrap();
        let part = |category, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id: Some(category),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(ids[0], vec![part(pay, 2500_00), part(bonus, 500_00)])
            .unwrap();
        let is_salary = || {
            v.list_transactions(BookingFilter::default())
                .unwrap()
                .transactions[0]
                .is_salary
        };
        assert!(is_salary());
        v.set_booking_salary_flag(ids[0], Some(false)).unwrap();
        assert!(!is_salary());
        // money out on the whole is no salary, although one part goes into the Salary category
        v.set_booking_salary_flag(ids[0], None).unwrap();
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET amount_cents = -1000_00 WHERE id = ?1",
                [ids[0]],
            )
            .unwrap();
        v.set_transaction_splits(ids[0], vec![part(pay, 200_00), part(bonus, -1200_00)])
            .unwrap();
        assert!(!is_salary());
    }

    /// A part without a category of a transfer split with a Salary part stays a transfer: only
    /// the part in the Salary category counts as income, not its uncategorized sibling.
    #[test]
    fn uncategorized_part_beside_a_salary_part_stays_a_transfer() {
        let (_d, v, ids) = vault_with(&[("Arbeitgeber", 3000_00, "Umbuchung", None)]);
        let pay = v
            .create_category("Lohn".into(), None, "tag".into(), "".into())
            .unwrap();
        v.set_category_role(pay, Some(CategoryRole::Salary))
            .unwrap();
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET booking_text = 'Umbuchung', \
                 counterparty_iban = 'DE75512108001245126199' WHERE id = ?1",
                [ids[0]],
            )
            .unwrap();
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id,
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(ids[0], vec![part(Some(pay), 2500_00), part(None, 500_00)])
            .unwrap();
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.income_cents, 2500_00);
        assert!(page.transactions[0].is_salary);
    }

    fn loan(v: &Vault) -> i64 {
        v.create_manual_loan(crate::loans::LoanSetup {
            name: "Kredit".into(),
            original_cents: None,
            anchor_date: "2026-01-01".into(),
            anchor_balance_cents: 1_000_00,
            interest_rate_ppm: None,
            match_expr: String::new(),
        })
        .unwrap()
    }

    fn uncategorized_part(amount_cents: i64) -> crate::models::TransactionSplitInput {
        crate::models::TransactionSplitInput {
            uuid: None,
            category_id: None,
            amount_cents,
            note: String::new(),
        }
    }

    /// The loan link of a part applies to that part only: its flow is Loan (no income), the
    /// sibling without a link counts as income.
    #[test]
    fn a_parts_own_loan_link_applies_to_that_part() {
        let (_d, v, ids) = vault_with(&[("Shop", 100_00, "Gutschrift", None)]);
        // from a stranger, not the own account `vault_with` gives every booking
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = '' WHERE id = ?1",
                [ids[0]],
            )
            .unwrap();
        v.set_transaction_splits(
            ids[0],
            vec![uncategorized_part(60_00), uncategorized_part(40_00)],
        )
        .unwrap();
        let first = v.list_transaction_splits(ids[0]).unwrap()[0].uuid.clone();
        let page = || v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page().income_cents, 100_00);
        v.set_split_part_loan(ids[0], first, Some(loan(&v)))
            .unwrap();
        assert_eq!(page().income_cents, 40_00);
    }

    /// A booking linked to a loan as a whole, split afterwards without the link being
    /// removed: the parts read as income, only the whole booking as a loan payment.
    #[test]
    fn a_stale_whole_booking_loan_link_does_not_reach_its_parts() {
        let (_d, v, ids) = vault_with(&[("Shop", 100_00, "Gutschrift", None)]);
        // from a stranger, not the own account `vault_with` gives every booking
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = '' WHERE id = ?1",
                [ids[0]],
            )
            .unwrap();
        v.set_booking_loan(ids[0], Some(loan(&v))).unwrap();
        let page = || v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page().income_cents, 0);
        // the parts arrive past the split guard, so the whole link stays
        v.db()
            .unwrap()
            .execute(
                "INSERT INTO transaction_splits(transaction_id, amount_cents, uuid, position)
                 VALUES (?1, 60_00, 'p1', 0), (?1, 40_00, 'p2', 1)",
                [ids[0]],
            )
            .unwrap();
        assert_eq!(page().income_cents, 100_00);
    }

    /// An uncategorised part of a bank ↔ payment-service transfer stays a transfer.
    #[test]
    fn a_payment_service_pair_transfer_reaches_its_uncategorized_parts() {
        let (_d, v, ids) = vault_with(&[("PayPal (Europe) S.a.r.l.", -50_00, "Aufladung", None)]);
        let db = v.db().unwrap();
        let (con, group): (i64, i64) = db
            .query_row(
                "SELECT connection_id, group_id FROM accounts WHERE id = ?1",
                [ids[0]],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        db.execute(
            "INSERT INTO accounts(connection_id, group_id, external_ref, name, kind, iban)
             VALUES (?1, ?2, 'PP', 'PayPal', 'payment_service', '')",
            params![con, group],
        )
        .unwrap();
        db.execute(
            "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, purpose, category_source)
             VALUES (?1, 'p1', '2024-03-05', 50_00, 'Bankgutschrift', 'Bankgutschrift', 'none')",
            [db.last_insert_rowid()],
        )
        .unwrap();
        drop(db);
        let bank_leg = ids[0];
        let page = || v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page().expense_cents, 0);
        v.set_transaction_splits(
            bank_leg,
            vec![uncategorized_part(-30_00), uncategorized_part(-20_00)],
        )
        .unwrap();
        assert_eq!(page().expense_cents, 0);

        let open = v
            .list_transactions(BookingFilter {
                uncategorized_only: true,
                ..BookingFilter::default()
            })
            .unwrap();
        assert!(open.transactions.is_empty());
    }

    /// A categorised part of a bank ↔ payment-service transfer keeps its flow; only the
    /// uncategorised part is a transfer (#2885).
    #[test]
    fn a_categorised_part_of_a_payment_service_pair_transfer_keeps_its_flow() {
        let (_d, v, ids) = vault_with(&[("PayPal (Europe) S.a.r.l.", -50_00, "Aufladung", None)]);
        let db = v.db().unwrap();
        let (con, group): (i64, i64) = db
            .query_row(
                "SELECT connection_id, group_id FROM accounts WHERE id = ?1",
                [ids[0]],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        db.execute(
            "INSERT INTO accounts(connection_id, group_id, external_ref, name, kind, iban)
             VALUES (?1, ?2, 'PP', 'PayPal', 'payment_service', '')",
            params![con, group],
        )
        .unwrap();
        db.execute(
            "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, purpose, category_source)
             VALUES (?1, 'p1', '2024-03-05', 50_00, 'Bankgutschrift', 'Bankgutschrift', 'none')",
            [db.last_insert_rowid()],
        )
        .unwrap();
        db.execute("INSERT INTO categories(name) VALUES ('Lebensmittel')", [])
            .unwrap();
        let groceries = db.last_insert_rowid();
        drop(db);
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id,
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(
            ids[0],
            vec![part(Some(groceries), -30_00), part(None, -20_00)],
        )
        .unwrap();
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        // only the groceries part is spent (page sums keep the sign); the rest stays a transfer
        assert_eq!(page.consumption_cents, -30_00);
        assert_eq!(page.expense_cents, -30_00);
    }

    /// The negative part of a split salary booking ("Gehalt" in the purpose, no category)
    /// is an expense like on `main`, not salary / income.
    #[test]
    fn a_negative_part_of_a_salary_booking_is_no_salary() {
        let (_d, v, ids) = vault_with(&[("Arbeitgeber", 200_00, "Gehalt Maerz", None)]);
        // from a stranger, not the own account `vault_with` gives every booking
        v.db()
            .unwrap()
            .execute(
                "UPDATE transactions SET counterparty_iban = '' WHERE id = ?1",
                [ids[0]],
            )
            .unwrap();
        v.set_transaction_splits(
            ids[0],
            vec![uncategorized_part(250_00), uncategorized_part(-50_00)],
        )
        .unwrap();
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!((page.income_cents, page.expense_cents), (250_00, -50_00));
        assert_eq!(page.transactions[0].split_count, 2);
    }

    /// A sale in a category that counts as consumption stays an investment, not a refund.
    #[test]
    fn security_sale_in_a_consumption_category_stays_an_investment() {
        let (_d, v, ids) = vault_with(&[(
            "Unbekanntes Wertpapier",
            100_00,
            "Verkauf",
            Some("Anlage/Wertpapierverkäufe"),
        )]);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Investment);
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!(page.expense_cents, 0);
    }

    /// A split part takes the security-category rules by its own category's name (#2885):
    /// money into a sale category is an investment, only the other part counts (as a refund).
    #[test]
    fn split_parts_follow_their_security_category_name() {
        let (_d, v, ids) = vault_with(&[("Depotbank", 100_00, "Gutschrift", None)]);
        let cat = |name: &str| {
            v.create_category(name.into(), None, "tag".into(), "".into())
                .unwrap()
        };
        let (sales, other) = (cat("Wertpapierverkäufe"), cat("Sonstiges"));
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id: Some(category_id),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(ids[0], vec![part(sales, 60_00), part(other, 40_00)])
            .unwrap();
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!((page.expense_cents, page.income_cents), (40_00, 0));
    }

    /// The rules apply to each part of a split booking.
    #[test]
    fn split_parts_follow_their_category_role() {
        let (_d, v, ids) = vault_with(&[("Shop", -50_00, "Sammelbuchung", None)]);
        let cat = |name: &str| {
            v.create_category(name.into(), None, "tag".into(), "".into())
                .unwrap()
        };
        let (home, side) = (cat("Haushalt"), cat("Nebenjob"));
        v.set_category_role(side, Some(CategoryRole::Income))
            .unwrap();
        let part = |category, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id: Some(category),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(ids[0], vec![part(home, 20_00), part(side, -70_00)])
            .unwrap();
        let page = v.list_transactions(BookingFilter::default()).unwrap();
        assert_eq!((page.income_cents, page.expense_cents), (-70_00, 20_00));
    }

    #[test]
    fn explicit_non_transfer_category_keeps_its_flow() {
        let (_d, v, ids) =
            vault_with(&[("Papa", 500_00, "Taschengeld", Some("Sonstige Einnahmen"))]);
        seed_income(&v);
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Income);
        assert_eq!(transfer_reason_of(&v, ids[0]), None);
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
        seed_income(&v);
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
        // not Neutral: a refund while it counts as consumption, income once it has that role
        assert_eq!(flow_of(&v, ids[0]), FlowKind::Consumption);
        seed_income(&v);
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
        seed_income(&v);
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

    /// "Other currencies" supplements the EUR sums of a totals context (#337): only what
    /// they leave out of the accounts they sum, nothing of an account outside the set.
    #[test]
    fn other_currencies_leave_out_accounts_outside_the_totals_set() {
        let (v, _dir) = demo("other-currencies-totals");
        let date = purchase(&v).booking_date;
        let usd = v
            .create_offline_account(
                "Dollar".into(),
                crate::models::AccountKind::Cash,
                "USD".into(),
                0,
            )
            .unwrap();
        let dollars = || {
            v.selection_flow_other_currencies(
                Vec::new(),
                Some(date.clone()),
                Some(date.clone()),
                true,
            )
            .unwrap()
            .into_iter()
            .find(|f| f.currency == "USD")
            .map(|f| f.consumption_cents)
            .unwrap_or(0)
        };
        v.save_manual_booking(
            usd,
            None,
            crate::offline::ManualBookingSetup {
                booking_date: date.clone(),
                amount_cents: -30_00,
                counterparty: "Diner".into(),
                purpose: String::new(),
                category_id: None,
                note: String::new(),
            },
        )
        .unwrap();
        // in the totals set: what the EUR sums leave out is shown as "other currency"
        assert_eq!(dollars(), 30_00);
        v.db()
            .unwrap()
            .execute("UPDATE accounts SET include_in_total=0 WHERE id=?1", [usd])
            .unwrap();
        // outside the totals set the booking is no part of these sums
        assert_eq!(dollars(), 0);
    }

    /// A split booking in another currency counts in "other currencies" by its parts and
    /// their shares, not by the whole booking per part (#2885).
    #[test]
    fn other_currencies_sum_the_parts_of_a_split_booking() {
        let (v, _dir) = demo("other-currencies-split");
        let date = purchase(&v).booking_date;
        let usd = v
            .create_offline_account(
                "Dollar".into(),
                crate::models::AccountKind::Cash,
                "USD".into(),
                0,
            )
            .unwrap();
        let (spent, neutral) = (
            category(&v, "Diner", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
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
        let part = |category_id, amount_cents| crate::models::TransactionSplitInput {
            uuid: None,
            category_id: Some(category_id),
            amount_cents,
            note: String::new(),
        };
        v.set_transaction_splits(id, vec![part(spent, -20_00), part(neutral, -10_00)])
            .unwrap();
        let usd = v
            .flow_other_currencies(BookingFilter::default())
            .unwrap()
            .into_iter()
            .find(|f| f.currency == "USD")
            .unwrap();
        assert_eq!(usd.consumption_cents, 20_00);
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

    /// #2345: the TV example — a split booking with one part linked to a manual loan keeps
    /// its category in category sums & budgets, moves that part's flow to `Loan` (out of
    /// consumption), and shows only the linked part (`shown_cents`) in the loan view.
    #[test]
    fn split_part_linked_to_loan_counts_in_category_and_loan_view_not_consumption() {
        let (v, _dir) = demo("split-loan-part-view");
        let b = purchase(&v);
        let (elec, neutral) = (
            category(&v, "Elektronik", None),
            category(&v, "Ausgelegt", Some(CategoryRole::Neutral)),
        );
        let (half, rest) = split(&v, &b, elec, neutral);
        let splits = v.list_transaction_splits(b.id).unwrap();
        let elec_uuid = splits
            .iter()
            .find(|s| s.category_id == Some(elec))
            .unwrap()
            .uuid
            .clone();
        let loan_id = loan(&v, "");
        let loan_name = v
            .list_accounts()
            .unwrap()
            .into_iter()
            .find(|a| a.id == loan_id)
            .unwrap()
            .name;

        let before = v
            .list_transactions(BookingFilter {
                account_ids: vec![b.account_id],
                limit: 5_000,
                ..Default::default()
            })
            .unwrap();
        v.set_split_part_loan(b.id, elec_uuid.clone(), Some(loan_id))
            .unwrap();

        // both light and full paths agree on the giro account
        let giro_filter = BookingFilter {
            account_ids: vec![b.account_id],
            limit: 5_000,
            ..Default::default()
        };
        let after = v.list_transactions(giro_filter.clone()).unwrap();
        same(&v, giro_filter);
        // consumption drops by the loan-linked part (`half` is negative, so consumption moves toward 0)
        assert_eq!(after.consumption_cents - before.consumption_cents, -half);
        // expense stays the same (both Consumption and Loan outflows are KpiSide::Expense)
        assert_eq!(after.expense_cents, before.expense_cents);
        // BookingPart exposes uuid and loan linkage
        let row = after.transactions.iter().find(|t| t.id == b.id).unwrap();
        assert_eq!(row.shown_cents, None);
        assert_eq!(row.parts.len(), 2);
        let elec_part = row.parts.iter().find(|p| p.uuid == elec_uuid).unwrap();
        assert_eq!(elec_part.loan_account_id, Some(loan_id));
        assert_eq!(elec_part.loan_account_name, loan_name);
        let other_part = row.parts.iter().find(|p| p.uuid != elec_uuid).unwrap();
        assert_eq!(other_part.loan_account_id, None);
        assert_eq!(other_part.loan_account_name, "");

        // category totals still count the loan-linked part under `Elektronik`
        let elec_cat = v
            .list_categories(None, None)
            .unwrap()
            .into_iter()
            .find(|c| c.id == elec)
            .unwrap();
        assert_eq!(elec_cat.total_cents, half);

        // loan view pulls the booking in with `shown_cents == Some(half)` on both paths
        let loan_filter = BookingFilter {
            account_ids: vec![loan_id],
            limit: 5_000,
            ..Default::default()
        };
        let loan_page = v.list_transactions(loan_filter.clone()).unwrap();
        same(&v, loan_filter);
        let in_loan = loan_page
            .transactions
            .iter()
            .find(|t| t.id == b.id)
            .unwrap();
        assert_eq!(in_loan.shown_cents, Some(half));
        assert_eq!(loan_page.consumption_cents, 0);
        assert_eq!(loan_page.expense_cents, half);

        // loan view + category of the OTHER (unlinked) part must drop the booking on BOTH
        // light and full paths as well as `count_transactions` (#2345)
        let mismatch_filter = BookingFilter {
            account_ids: vec![loan_id],
            category_id: Some(neutral),
            limit: 5_000,
            ..Default::default()
        };
        let mismatch_page = v.list_transactions(mismatch_filter.clone()).unwrap();
        same(&v, mismatch_filter.clone());
        assert!(mismatch_page.transactions.is_empty());
        assert_eq!(mismatch_page.total_count, 0);
        assert_eq!(v.count_transactions(mismatch_filter.clone()).unwrap(), 0);
        assert!(
            v.set_checked_for_filter(mismatch_filter.clone(), !b.checked)
                .unwrap()
                .is_empty()
        );
        // tagged booking in loan view: tag_totals uses the linked part share (`half`), and
        // excludes the booking under the mismatched category filter (#2345)
        let tag = v.create_tag("TV-Rate".into(), String::new()).unwrap();
        // a split booking carries its tags on its parts (#2773): both parts
        for part in v.list_transaction_splits(b.id).unwrap() {
            v.set_part_tags(b.id, part.uuid, vec![tag.id]).unwrap();
        }
        let loan_tags = v
            .tag_totals(BookingFilter {
                account_ids: vec![loan_id],
                ..Default::default()
            })
            .unwrap();
        let tv_tag = loan_tags.iter().find(|t| t.tag_id == Some(tag.id)).unwrap();
        assert_eq!(tv_tag.booking_count, 1);
        assert_eq!(tv_tag.sum_cents, half);
        assert!(v.tag_totals(mismatch_filter).unwrap().is_empty());
        // loan view + category of the LINKED part keeps it on all paths
        let match_filter = BookingFilter {
            account_ids: vec![loan_id],
            category_id: Some(elec),
            limit: 5_000,
            ..Default::default()
        };
        let match_page = v.list_transactions(match_filter.clone()).unwrap();
        same(&v, match_filter.clone());
        assert_eq!(match_page.total_count, 1);
        assert_eq!(v.count_transactions(match_filter.clone()).unwrap(), 1);
        assert_eq!(
            v.set_checked_for_filter(match_filter, !b.checked).unwrap(),
            vec![b.id]
        );

        // loan view + a tag only on the OTHER (unlinked) part drops the booking on all paths,
        // like a category (#2773)
        for part in v.list_transaction_splits(b.id).unwrap() {
            let tags = if part.category_id == Some(neutral) {
                vec![tag.id]
            } else {
                Vec::new()
            };
            v.set_part_tags(b.id, part.uuid, tags).unwrap();
        }
        let tag_mismatch = BookingFilter {
            account_ids: vec![loan_id],
            tag_ids: vec![tag.id],
            limit: 5_000,
            ..Default::default()
        };
        let tag_page = v.list_transactions(tag_mismatch.clone()).unwrap();
        same(&v, tag_mismatch.clone());
        assert!(tag_page.transactions.is_empty());
        assert_eq!(v.count_transactions(tag_mismatch.clone()).unwrap(), 0);
        assert!(
            !v.tag_account_counts(tag.id)
                .unwrap()
                .iter()
                .any(|c| c.account_id == loan_id)
        );
        assert!(
            v.set_checked_for_filter(tag_mismatch, !b.checked)
                .unwrap()
                .is_empty()
        );

        // combined view (giro + loan) shows the full booking (`shown_cents == None`)
        let combined_filter = BookingFilter {
            account_ids: vec![b.account_id, loan_id],
            limit: 5_000,
            ..Default::default()
        };
        let combined = v.list_transactions(combined_filter.clone()).unwrap();
        same(&v, combined_filter);
        let in_combined = combined.transactions.iter().find(|t| t.id == b.id).unwrap();
        assert_eq!(in_combined.shown_cents, None);
        let _ = rest;
    }

    /// #2345: editing or removing splits on a booking with a loan-linked part preserves UUIDs
    /// on matching-amount replacement, refreshes loan balances on amount changes/deletes, and
    /// keeps valid part links intact across `enforce_split_rules`.
    #[test]
    fn editing_and_removing_splits_updates_part_loan_links() {
        let (v, _dir) = demo("split-loan-part-lifecycle");
        let b = purchase(&v);
        let (a, c) = (category(&v, "Teil A", None), category(&v, "Teil B", None));
        let input = |uuid, category_id, amount_cents| TransactionSplitInput {
            uuid,
            category_id: Some(category_id),
            amount_cents,
            note: String::new(),
        };
        // distinct amounts so matching-amount UUID inheritance (ADR 0004) is unambiguous
        let part_a = -4_00;
        let part_b = b.amount_cents - part_a;
        assert_ne!(part_a, part_b);
        v.set_transaction_splits(b.id, vec![input(None, a, part_a), input(None, c, part_b)])
            .unwrap();
        let splits = v.list_transaction_splits(b.id).unwrap();
        let u1 = splits[0].uuid.clone();
        let loan_id = loan(&v, "");
        let anchor_bal = v
            .list_manual_loans()
            .unwrap()
            .into_iter()
            .find(|l| l.account_id == loan_id)
            .unwrap()
            .status
            .remaining_cents;

        v.set_split_part_loan(b.id, u1.clone(), Some(loan_id))
            .unwrap();
        let remaining = || {
            v.list_manual_loans()
                .unwrap()
                .into_iter()
                .find(|l| l.account_id == loan_id)
                .unwrap()
                .status
                .remaining_cents
        };
        let links_for_b = || {
            v.list_loan_links()
                .unwrap()
                .into_iter()
                .filter(|l| l.transaction_id == b.id)
                .collect::<Vec<_>>()
        };
        assert_eq!(remaining(), anchor_bal + part_a);

        // 1. Editing splits is allowed and matching-amount replacement (`uuid: None`) inherits u1
        v.set_transaction_splits(b.id, vec![input(None, a, part_a), input(None, c, part_b)])
            .unwrap();
        let links = links_for_b();
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].part_uuid, u1);
        assert_eq!(remaining(), anchor_bal + part_a);

        // 2. Changing the linked part's amount (keeping u1) refreshes the loan balance
        let new_a = part_a + 1_00; // 1 € smaller outflow
        let new_b = b.amount_cents - new_a;
        v.set_transaction_splits(
            b.id,
            vec![input(Some(u1.clone()), a, new_a), input(None, c, new_b)],
        )
        .unwrap();
        assert_eq!(remaining(), anchor_bal + new_a);

        // 3. `enforce_split_rules` keeps the valid part link while dropping orphaned part links
        {
            let db = v.db().unwrap();
            db.execute(
                "INSERT INTO loan_links(transaction_id, part_uuid, loan_account_id, source)
                 VALUES (?1, 'orphan-uuid', ?2, 'manual')",
                params![b.id, loan_id],
            )
            .unwrap();
            crate::planning::enforce_split_rules(&db).unwrap();
        }
        let links = links_for_b();
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].part_uuid, u1);

        // 4. Removing the split removes the part loan link and restores the loan balance
        v.replace_split_with_category(b.id, Some(a)).unwrap();
        assert!(links_for_b().is_empty());
        assert_eq!(remaining(), anchor_bal);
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
    fn narrow_scan_matches_display_for_demo_and_merchant_table() {
        let (v, _dir) = demo("class-display");
        let db = v.db().unwrap();
        // Exercise every bundled merchant, including its type-specific flow.
        let mut insert = db
            .prepare(
                "INSERT INTO transactions(account_id, external_id, booking_date, value_date,
             amount_cents, counterparty, purpose)
             SELECT id, ?1, '2026-01-02', '2026-01-02', -123, ?2, ?3
             FROM accounts WHERE deleted_ms IS NULL LIMIT 1",
            )
            .unwrap();
        for (i, [_, name, needles, ..]) in
            crate::data_tables::rows::<9>(include_str!("../../data/merchants.tsv")).enumerate()
        {
            insert
                .execute(params![format!("class-{i}"), name, needles])
                .unwrap();
        }
        let classes = v.booking_classes(&db).unwrap();
        let displayed = v.bookings_where(&db, "1", []).unwrap();
        assert_eq!(classes.len(), displayed.len());
        for b in displayed {
            let class = &classes[&b.id];
            assert_eq!(class.flow, b.flow, "booking {}", b.id);
            assert_eq!(&*class.merchant, b.merchant.key);
            assert_eq!(&*class.name, b.merchant.name.to_lowercase());
        }
    }

    #[test]
    fn recognition_survives_note_writes_but_tracks_each_text_field() {
        let (v, _dir) = demo("class-text");
        let db = v.db().unwrap();
        let id: i64 = db
            .query_row(
                "SELECT id FROM transactions WHERE deleted_ms IS NULL LIMIT 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        db.execute("UPDATE transactions SET category_id=NULL, counterparty='Demo', purpose='', booking_text='',
                    salary_flag=0, counterparty_iban='', amount_cents=-123 WHERE id=?1", [id]).unwrap();
        let before = v.booking_classes(&db).unwrap();
        db.execute("UPDATE transactions SET note='Test' WHERE id=?1", [id])
            .unwrap();
        let after = v.booking_classes(&db).unwrap();
        assert!(!Arc::ptr_eq(&before, &after));
        assert!(Arc::ptr_eq(&before[&id].merchant, &after[&id].merchant));
        for (column, value, flow) in [
            ("counterparty", "Umbuchung", FlowKind::Transfer),
            ("booking_text", "Darlehen", FlowKind::Loan),
            ("purpose", "Sparplan", FlowKind::Investment),
        ] {
            db.execute(
                &format!("UPDATE transactions SET {column}=?1 WHERE id=?2"),
                params![value, id],
            )
            .unwrap();
            assert_eq!(v.booking_classes(&db).unwrap()[&id].flow, flow);
        }
        assert_ne!(text_key("a", "bc", ""), text_key("ab", "c", ""));
        crate::i18n::with_language(crate::i18n::Lang::En, || {
            let en = v.booking_classes(&db).unwrap();
            crate::i18n::with_language(crate::i18n::Lang::De, || {
                assert!(v.cached_booking_classes(&db).is_none());
                assert!(!Arc::ptr_eq(&en, &v.booking_classes(&db).unwrap()));
            });
        });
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
