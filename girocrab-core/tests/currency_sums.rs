//! Multi-currency invariance cross-check (#2335, step 1; rule from #569):
//!
//! Seeds the deterministic demo vault, snapshots every Euro sum across Rust and
//! SQL aggregates, injects foreign-currency bookings (whole, split, and with a
//! linked refund), and asserts that no Euro figure moves — only the per-currency
//! companion figures (`*_other_currencies`, `summary` for that currency, and the
//! single-account view of the foreign account) reflect them.
//!
//! When a new aggregate is added to `girocrab-core`, add it to `EurSnapshot` so
//! this test guards it against cross-currency addition too.

#![allow(clippy::inconsistent_digit_grouping)]

use std::collections::BTreeMap;
use std::sync::Arc;

use girocrab_core::export::{Camt053Request, CamtVersion};
use girocrab_core::local_api::ShareScope;
use girocrab_core::models::{
    AccountKind, BookingDirection, BookingFilter, BookingScope, CategoryRole, CurrencyFlow,
    PeriodCashflow, PeriodGranularity, SelectionFlow, TransactionSplitInput,
};
use girocrab_core::offline::ManualBookingSetup;
use girocrab_core::vault::Vault;
use jiff::civil::Date;
use rusqlite::{Connection, params};
use serde_json::{Value, json};

const KEY: [u8; 32] = [0x57; 32];

struct Tmp(std::path::PathBuf);

impl Tmp {
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir()
            .join("girocrab-tests")
            .join(format!("{tag}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn path(&self, name: &str) -> String {
        self.0.join(name).to_string_lossy().into()
    }

    fn conn(&self, name: &str) -> Connection {
        let c = Connection::open(self.path(name)).unwrap();
        c.execute_batch(&format!("PRAGMA key = \"x'{}'\";", hex::encode(KEY)))
            .unwrap();
        c
    }
}

impl Drop for Tmp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn demo_vault(tag: &str) -> (Arc<Vault>, Tmp) {
    let tmp = Tmp::new(tag);
    let v = Vault::open(tmp.path("v.girocrab"), KEY.to_vec()).unwrap();
    v.seed_demo_data().unwrap();
    (v, tmp)
}

fn today() -> Date {
    jiff::ZonedDateTime::now().date()
}

fn shift_months(d: Date, delta: i32, day: i8) -> Date {
    let total = i32::from(d.year()) * 12 + (i32::from(d.month()) - 1) + delta;
    let y = total.div_euclid(12) as i16;
    let m = (total.rem_euclid(12) + 1) as i8;
    Date::new(y, m, day).unwrap()
}

fn share_all_accounts(v: &Vault) {
    let ids: Vec<i64> = v
        .list_accounts()
        .unwrap()
        .into_iter()
        .map(|a| a.id)
        .collect();
    v.set_local_api_scope(ShareScope {
        enabled: true,
        account_ids: ids,
        ..Default::default()
    })
    .unwrap();
}

fn api_summary(v: &Vault, from: &str, to: &str) -> Value {
    let req = json!({
        "v": 1,
        "method": "summary",
        "params": { "date_from": from, "date_to": to }
    })
    .to_string();
    let resp: Value = serde_json::from_str(&v.local_api_request(&req)).unwrap();
    assert!(resp.get("error").is_none(), "summary error: {resp}");
    resp["result"].clone()
}

/// Extracts `(OPBD, CLBD)` balance tags from a CAMT.053 statement XML.
fn camt_opbd_clbd(xml: &str) -> (String, String) {
    let extract = |code: &str| -> String {
        let marker = format!("<Cd>{code}</Cd>");
        let pos = xml
            .find(&marker)
            .unwrap_or_else(|| panic!("missing {code} in CAMT XML"));
        let rest = &xml[pos..];
        let end = rest.find("</Bal>").unwrap();
        rest[..end].to_string()
    };
    (extract("OPBD"), extract("CLBD"))
}

#[derive(Debug, PartialEq)]
struct PageSumTuple {
    income_cents: i64,
    expense_cents: i64,
    consumption_cents: i64,
    investment_cents: i64,
    perk_cents: i64,
    flow: (i64, i64, i64),
}

fn page_sums(v: &Vault, filter: BookingFilter) -> PageSumTuple {
    let p = v.list_transactions(filter).unwrap();
    PageSumTuple {
        income_cents: p.income_cents,
        expense_cents: p.expense_cents,
        consumption_cents: p.consumption_cents,
        investment_cents: p.investment_cents,
        perk_cents: p.perk_cents,
        flow: flow_tuple(&p.flow),
    }
}

fn flow_tuple(f: &SelectionFlow) -> (i64, i64, i64) {
    (f.consumption_cents, f.invested_cents, f.income_cents)
}

fn period_tuples(v: &[PeriodCashflow]) -> Vec<(String, i64, i64)> {
    v.iter()
        .map(|p| (p.key.clone(), p.income_cents, p.expense_cents))
        .collect()
}

/// Compares two dated series on all dates present in both, so a test run crossing
/// midnight does not fail due to a one-day shift in `balance_history` / `depot_value_history`.
fn assert_same_on_shared_dates<T: PartialEq + std::fmt::Debug>(
    after: &BTreeMap<String, T>,
    before: &BTreeMap<String, T>,
    label: &str,
) {
    let mut shared = 0usize;
    for (date, before_val) in before {
        if let Some(after_val) = after.get(date) {
            assert_eq!(after_val, before_val, "{label} differed on {date}");
            shared += 1;
        }
    }
    assert!(shared > 0, "{label}: no overlapping dates");
}

/// Anchors selected from the seeded demo vault before injecting foreign-currency data.
struct Anchors {
    giro_id: i64,
    visa_id: i64,
    order_ids: Vec<i64>,
    budget_cat: i64,
    budget_parent: Option<i64>,
    invest_cat: i64,
    demo_tag: i64,
    merchant_key: String,
    merchant_counterparty: String,
    loan_match_text: String,
    month_from: String,
    month_to: String,
    summary_from: String,
    summary_to: String,
    year: i32,
    month: u32,
}

impl Anchors {
    fn from_demo(v: &Vault) -> Self {
        let accounts = v.list_accounts().unwrap();
        let giro_id = accounts
            .iter()
            .find(|a| a.kind == AccountKind::Checking && a.currency == "EUR")
            .unwrap()
            .id;
        let visa_id = accounts
            .iter()
            .find(|a| a.kind == AccountKind::CreditCard && a.currency == "EUR")
            .unwrap()
            .id;
        let order_ids: Vec<i64> = accounts
            .iter()
            .filter(|a| a.kind == AccountKind::Order)
            .map(|a| a.id)
            .collect();

        let d = today();
        let year = i32::from(d.year());
        let month = d.month() as u32;
        let month_from = format!("{year:04}-{month:02}-01");
        let month_to = format!("{year:04}-{month:02}-31");
        let summary_from = (d - jiff::SignedDuration::from_hours(180 * 24)).to_string();
        let summary_to = d.to_string();

        let cats = v.list_categories(None, None).unwrap();
        let budget_cat_row = cats
            .iter()
            .find(|c| c.budget_cents.is_some())
            .expect("demo vault has budgeted categories");
        let budget_cat = budget_cat_row.id;
        let budget_parent = budget_cat_row.parent_id;

        // Dedicated leaf investment category so assertions stay independent of demo starter rules.
        let invest_cat = v
            .create_category(
                "Test-Investment".into(),
                None,
                "chart.line.uptrend.xyaxis".into(),
                "#22aa66".into(),
            )
            .unwrap();
        v.set_category_role(invest_cat, Some(CategoryRole::Investment))
            .unwrap();

        let demo_tag = v
            .list_tags()
            .unwrap()
            .into_iter()
            .find(|t| t.booking_count > 0)
            .expect("demo vault has used tags")
            .id;

        let rewe = v
            .list_transactions(BookingFilter {
                account_ids: vec![giro_id],
                ..Default::default()
            })
            .unwrap()
            .transactions
            .into_iter()
            .find(|b| !b.merchant.key.is_empty() && !b.counterparty.is_empty())
            .expect("demo giro has a booking with merchant");

        let loan_match_text = v
            .list_manual_loans()
            .unwrap()
            .first()
            .map(|l| l.setup.match_expr.replace('"', ""))
            .unwrap_or_else(|| "Autobank".into());

        Self {
            giro_id,
            visa_id,
            order_ids,
            budget_cat,
            budget_parent,
            invest_cat,
            demo_tag,
            merchant_key: rewe.merchant.key,
            merchant_counterparty: rewe.counterparty,
            loan_match_text,
            month_from,
            month_to,
            summary_from,
            summary_to,
            year,
            month,
        }
    }
}

/// Every Euro aggregate in `girocrab-core` (Rust and SQL) captured at one point in time.
#[derive(Debug, PartialEq)]
struct EurSnapshot {
    // Kopfzahlen
    flow_all: (i64, i64, i64),
    flow_month: (i64, i64, i64),
    flow_totals_all: (i64, i64, i64),
    flow_totals_month: (i64, i64, i64),

    // Listensummen (cached + full, scopes, category & tag filter, running/day balances)
    page_cached_all: PageSumTuple,
    page_full_all: PageSumTuple,
    page_totals: PageSumTuple,
    page_everyday: PageSumTuple,
    page_investment: PageSumTuple,
    page_budget_cat: PageSumTuple,
    page_demo_tag: PageSumTuple,
    eur_pair_day_balances: Vec<(String, i64)>,

    // Cashflow
    cashflow_month: Vec<(String, i64, i64)>,
    cashflow_quarter: Vec<(String, i64, i64)>,
    cashflow_year: Vec<(String, i64, i64)>,
    cashflow_month_totals: Vec<(String, i64, i64)>,

    // Kategorien & Budgets
    categories_all: Vec<(i64, i64, u32)>,
    categories_month: Vec<(i64, i64, u32)>,
    categories_filtered_expense: Vec<(i64, i64, u32)>,
    categories_filtered_tag: Vec<(i64, i64, u32)>,
    cat_history_year: Vec<(String, i64)>,
    cat_history_month: Vec<(String, i64)>,
    cat_history_day: Vec<(String, i64)>,
    budget_progress: Vec<(i64, i64, i64)>,

    // Dashboard & Konten-/Gruppensummen
    dash_monthly: Vec<(String, i64, i64, i64)>,
    dash_plans: Vec<(String, i64, i64)>,
    dash_perks: (i64, i64, u32, i64, u32, i64),
    account_group_eur_balances: BTreeMap<i64, i64>,
    user_group_eur_balances: BTreeMap<String, i64>,
    order_eur_summary: Option<(u64, u64, i64, i64)>,

    // Tag-Summen (SQL path + class-filtered `kept_shares` path + category filter)
    tag_sums_all: BTreeMap<Option<i64>, i64>,
    tag_sums_everyday: BTreeMap<Option<i64>, i64>,
    tag_sums_investment: BTreeMap<Option<i64>, i64>,
    tag_sums_budget_cat: BTreeMap<Option<i64>, i64>,

    // Händler-Historie
    merchant_all: (u32, i64, i64),
    merchant_giro: (u32, i64, i64),

    // Darlehen
    manual_loans: Vec<(i64, i64, i64, i64)>,

    // Wiederkehrende Buchungen
    recurring_month_totals: (i64, i64, i64),
    recurring_snapshot_totals: (i64, i64, i64),

    // Lokale Schnittstelle (`summary` EUR rows)
    api_summary_eur_total: Option<(i64, i64, u64)>,
    api_summary_eur_categories: BTreeMap<Option<i64>, i64>,

    // Export-Summen (CAMT.053 OPBD/CLBD)
    camt_giro: (String, String),
    camt_visa: (String, String),
}

impl EurSnapshot {
    fn capture(v: &Vault, a: &Anchors) -> Self {
        let cat_map = |rows: Vec<girocrab_core::models::Category>| -> Vec<(i64, i64, u32)> {
            rows.into_iter()
                .map(|c| (c.id, c.total_cents, c.transaction_count))
                .collect()
        };
        let hist_map = |key_len: u32| -> Vec<(String, i64)> {
            v.category_history_by_unit(a.budget_cat, vec![], None, None, key_len)
                .unwrap()
                .into_iter()
                .map(|p| (p.period, p.cents))
                .collect()
        };
        // Option A (#2335, #2346): a tag used only on USD bookings under a filter appears
        // with `sum_cents == 0` so `booking_count` matches the list; drop zero entries here
        // so the Euro sum comparison only fails if a non-zero EUR amount changes.
        let tag_map = |filter: BookingFilter| -> BTreeMap<Option<i64>, i64> {
            v.tag_totals(filter)
                .unwrap()
                .into_iter()
                .filter(|t| t.sum_cents != 0)
                .map(|t| (t.tag_id, t.sum_cents))
                .collect()
        };

        let eur_pair_day_balances = v
            .list_transactions(BookingFilter {
                account_ids: vec![a.giro_id, a.visa_id],
                limit: 20,
                with_balances: true,
                ..Default::default()
            })
            .unwrap()
            .day_balances
            .into_iter()
            .map(|d| (d.date, d.balance_cents))
            .collect();

        let dash = v.investment_dashboard(6).unwrap();
        let mhist = v
            .merchant_history(a.merchant_key.clone(), a.giro_id)
            .unwrap();
        let rec_month = v.recurring_month(vec![], a.year, a.month).unwrap();
        let rec_snap = v.recurring_snapshot(vec![], a.year, a.month).unwrap();

        let summary = api_summary(v, &a.summary_from, &a.summary_to);
        let api_summary_eur_total = summary["totals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["currency"] == "EUR")
            .map(|t| {
                (
                    t["income_cents"].as_i64().unwrap(),
                    t["expense_cents"].as_i64().unwrap(),
                    t["booking_count"].as_u64().unwrap(),
                )
            });
        let api_summary_eur_categories = summary["by_category"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|c| c["currency"] == "EUR")
            .map(|c| (c["category_id"].as_i64(), c["net_cents"].as_i64().unwrap()))
            .collect();

        let camt_for = |account_id: i64| {
            let xml = v
                .camt053_export(Camt053Request {
                    account_id,
                    date_from: None,
                    date_to: None,
                    booking_ids: None,
                    version: CamtVersion::V08,
                    created_at: "2026-12-03T10:00:00+01:00".into(),
                })
                .unwrap();
            camt_opbd_clbd(&xml)
        };

        let order_eur_summary = if a.order_ids.is_empty() {
            None
        } else {
            v.order_selection_summary(a.order_ids.clone(), None, None)
                .unwrap()
                .into_iter()
                .find(|s| s.currency == "EUR")
                .map(|s| {
                    (
                        s.order_count,
                        s.credit_count,
                        s.order_value_cents,
                        s.credit_value_cents,
                    )
                })
        };

        Self {
            flow_all: flow_tuple(&v.selection_flow(vec![], None, None).unwrap()),
            flow_month: flow_tuple(
                &v.selection_flow(vec![], Some(a.month_from.clone()), Some(a.month_to.clone()))
                    .unwrap(),
            ),
            flow_totals_all: flow_tuple(&v.selection_flow_for_totals(vec![], None, None).unwrap()),
            flow_totals_month: flow_tuple(
                &v.selection_flow_for_totals(
                    vec![],
                    Some(a.month_from.clone()),
                    Some(a.month_to.clone()),
                )
                .unwrap(),
            ),

            page_cached_all: page_sums(
                v,
                BookingFilter {
                    limit: 10,
                    ..Default::default()
                },
            ),
            page_full_all: page_sums(v, BookingFilter::default()),
            page_totals: page_sums(
                v,
                BookingFilter {
                    respect_in_total: true,
                    limit: 10,
                    ..Default::default()
                },
            ),
            page_everyday: page_sums(
                v,
                BookingFilter {
                    scope: BookingScope::Everyday,
                    limit: 10,
                    ..Default::default()
                },
            ),
            page_investment: page_sums(
                v,
                BookingFilter {
                    scope: BookingScope::Investments,
                    limit: 10,
                    ..Default::default()
                },
            ),
            page_budget_cat: page_sums(
                v,
                BookingFilter {
                    category_id: Some(a.budget_cat),
                    limit: 10,
                    ..Default::default()
                },
            ),
            page_demo_tag: page_sums(
                v,
                BookingFilter {
                    tag_ids: vec![a.demo_tag],
                    limit: 10,
                    ..Default::default()
                },
            ),
            eur_pair_day_balances,

            cashflow_month: period_tuples(
                &v.cashflow_by_period(PeriodGranularity::Month, 6, None, false)
                    .unwrap(),
            ),
            cashflow_quarter: period_tuples(
                &v.cashflow_by_period(PeriodGranularity::Quarter, 4, None, false)
                    .unwrap(),
            ),
            cashflow_year: period_tuples(
                &v.cashflow_by_period(PeriodGranularity::Year, 2, None, false)
                    .unwrap(),
            ),
            cashflow_month_totals: period_tuples(
                &v.cashflow_by_period(PeriodGranularity::Month, 6, None, true)
                    .unwrap(),
            ),

            categories_all: cat_map(v.list_categories(None, None).unwrap()),
            categories_month: cat_map(
                v.list_categories(Some(a.month_from.clone()), Some(a.month_to.clone()))
                    .unwrap(),
            ),
            categories_filtered_expense: cat_map(
                v.list_categories_filtered(None, None, vec![], None, BookingDirection::Expense)
                    .unwrap(),
            ),
            categories_filtered_tag: cat_map(
                v.list_categories_filtered_amount(
                    None,
                    None,
                    vec![],
                    None,
                    BookingDirection::All,
                    None,
                    None,
                    vec![a.demo_tag],
                    false,
                )
                .unwrap(),
            ),
            cat_history_year: hist_map(4),
            cat_history_month: hist_map(7),
            cat_history_day: hist_map(10),
            budget_progress: v
                .list_category_budget_progress(a.year, a.month)
                .unwrap()
                .into_iter()
                .map(|b| (b.category_id, b.spent_cents, b.remaining_cents))
                .collect(),

            dash_monthly: dash
                .monthly
                .into_iter()
                .map(|m| {
                    (
                        m.month,
                        m.consumption_cents,
                        m.investment_cents,
                        m.income_cents,
                    )
                })
                .collect(),
            dash_plans: dash
                .plans
                .into_iter()
                .map(|p| (p.merchant.key, p.monthly_cents, p.total_invested_cents))
                .collect(),
            dash_perks: (
                dash.total_monthly_cents,
                dash.saveback_earned_cents,
                dash.saveback_count,
                dash.roundup_invested_cents,
                dash.roundup_count,
                dash.perks_this_month_cents,
            ),
            account_group_eur_balances: v
                .list_account_groups()
                .unwrap()
                .into_iter()
                .map(|g| (g.id, g.balance_cents))
                .collect(),
            user_group_eur_balances: v
                .list_user_groups()
                .unwrap()
                .into_iter()
                .map(|g| (g.uuid, g.balance_cents))
                .collect(),
            order_eur_summary,

            tag_sums_all: tag_map(BookingFilter::default()),
            tag_sums_everyday: tag_map(BookingFilter {
                scope: BookingScope::Everyday,
                ..Default::default()
            }),
            tag_sums_investment: tag_map(BookingFilter {
                scope: BookingScope::Investments,
                ..Default::default()
            }),
            tag_sums_budget_cat: tag_map(BookingFilter {
                category_id: Some(a.budget_cat),
                ..Default::default()
            }),

            merchant_all: (
                mhist.all.count,
                mhist.all.total_cents,
                mhist.all.average_cents,
            ),
            merchant_giro: (
                mhist.account.count,
                mhist.account.total_cents,
                mhist.account.average_cents,
            ),

            manual_loans: v
                .list_manual_loans()
                .unwrap()
                .into_iter()
                .map(|l| {
                    (
                        l.account_id,
                        l.status.remaining_cents,
                        l.status.paid_cents,
                        l.status.interest_cents,
                    )
                })
                .collect(),

            recurring_month_totals: (
                rec_month.open_expense_cents,
                rec_month.open_income_cents,
                rec_month.booked_expense_cents,
            ),
            recurring_snapshot_totals: (
                rec_snap.month.open_expense_cents,
                rec_snap.month.open_income_cents,
                rec_snap.month.booked_expense_cents,
            ),

            api_summary_eur_total,
            api_summary_eur_categories,

            camt_giro: camt_for(a.giro_id),
            camt_visa: camt_for(a.visa_id),
        }
    }
}

/// Inserts a rich set of USD bookings (whole, split, refunded, perks, savings plan,
/// recurring, and loan-matching text) on a new USD account included in totals.
fn inject_usd_world(v: &Vault, a: &Anchors) -> i64 {
    let usd = v
        .create_offline_account(
            "USD Konto".into(),
            AccountKind::Checking,
            "USD".into(),
            500_00,
        )
        .unwrap();
    // Place USD account into the first existing user group (alongside EUR accounts).
    if let Some(group) = v
        .list_user_groups()
        .unwrap()
        .into_iter()
        .find(|g| !g.is_ungrouped)
    {
        v.move_account_to_group(usd, Some(group.uuid), Some(99))
            .unwrap();
    }
    let d = today();
    let today_s = d.to_string();
    let book = |date: String, cents: i64, who: &str, purpose: &str, cat: Option<i64>| -> i64 {
        v.save_manual_booking(
            usd,
            None,
            ManualBookingSetup {
                booking_date: date,
                amount_cents: cents,
                counterparty: who.into(),
                purpose: purpose.into(),
                category_id: cat,
                note: String::new(),
            },
        )
        .unwrap()
    };

    // 1. Whole bookings: consumption (demo merchant + budgeted category + tag),
    //    income, savings plan, perks (Saveback & Round up), loan-matching text.
    let whole_shop = book(
        today_s.clone(),
        -45_00,
        &a.merchant_counterparty,
        "USD Einkauf",
        Some(a.budget_cat),
    );
    v.set_booking_tags(whole_shop, vec![a.demo_tag]).unwrap();

    book(
        today_s.clone(),
        250_00,
        "US Employer Inc.",
        "Salary USD",
        None,
    );
    book(
        today_s.clone(),
        -100_00,
        "Vanguard ETF",
        "Sparplan USD",
        Some(a.invest_cat),
    );
    book(
        today_s.clone(),
        5_00,
        "Foreign Broker",
        "Saveback USD",
        None,
    );
    book(
        today_s.clone(),
        -3_00,
        "Foreign Broker",
        "Round up USD",
        None,
    );
    book(
        today_s.clone(),
        -300_00,
        &a.loan_match_text,
        "Rate USD",
        None,
    );

    // Recurring USD series: one booked in the current month, one still open.
    let day = d.day().min(28);
    for delta in [-2, -1, 0] {
        book(
            shift_months(d, delta, day).to_string(),
            -19_99,
            "StreamBox USD",
            "Monthly USD",
            None,
        );
    }
    for delta in [-2, -1] {
        book(
            shift_months(d, delta, 28).to_string(),
            -29_99,
            "CloudHost USD",
            "Monthly Hosting USD",
            None,
        );
    }

    // 2. Split booking: part in budgeted consumption category, part in investment category.
    let split_id = book(
        today_s.clone(),
        -80_00,
        "Split USD Store",
        "Aufgeteilt USD",
        None,
    );
    v.set_transaction_splits(
        split_id,
        vec![
            TransactionSplitInput {
                uuid: None,
                category_id: Some(a.budget_cat),
                amount_cents: -50_00,
                note: "Alltag USD".into(),
            },
            TransactionSplitInput {
                uuid: None,
                category_id: Some(a.invest_cat),
                amount_cents: -30_00,
                note: "Sparen USD".into(),
            },
        ],
    )
    .unwrap();
    v.set_booking_tags(split_id, vec![a.demo_tag]).unwrap();

    // 3. Booking with partial linked refund (both tagged, both in budgeted category).
    let orig_id = book(
        today_s.clone(),
        -60_00,
        "Online Shop USD",
        "Bestellung USD",
        Some(a.budget_cat),
    );
    let refund_id = book(
        today_s,
        20_00,
        "Online Shop USD",
        "Erstattung USD",
        Some(a.budget_cat),
    );
    v.set_booking_tags(orig_id, vec![a.demo_tag]).unwrap();
    v.set_booking_tags(refund_id, vec![a.demo_tag]).unwrap();
    v.link_refund(refund_id, String::new(), orig_id, String::new())
        .unwrap();

    // Re-run rules (triggers loan rule matching too) and include USD in local API scope.
    v.apply_rules(true).unwrap();
    share_all_accounts(v);
    usd
}

#[test]
fn non_eur_bookings_leave_every_euro_sum_unchanged() {
    for net_refunds in [false, true] {
        let (v, _tmp) = demo_vault(if net_refunds {
            "currency-sums-net"
        } else {
            "currency-sums-raw"
        });
        v.set_net_refunds_in_stats(net_refunds).unwrap();
        share_all_accounts(&v);
        let a = Anchors::from_demo(&v);

        let before = EurSnapshot::capture(&v, &a);
        let balance_history_before: BTreeMap<String, i64> = v
            .balance_history(vec![], 60)
            .unwrap()
            .into_iter()
            .map(|p| (p.date, p.balance_cents))
            .collect();
        let depot_history_before: BTreeMap<String, (i64, u32, u32)> = v
            .depot_value_history(vec![], 60)
            .unwrap()
            .into_iter()
            .map(|p| (p.date, (p.value_cents, p.covered_depots, p.total_depots)))
            .collect();
        assert!(
            v.flow_other_currencies(BookingFilter::default())
                .unwrap()
                .is_empty(),
            "demo vault starts without foreign-currency flows"
        );

        let usd = inject_usd_world(&v, &a);

        // 1. Euro invariance: not a single EUR figure may move.
        let after = EurSnapshot::capture(&v, &a);
        assert_eq!(
            after, before,
            "Euro sums changed after adding USD bookings (net_refunds={net_refunds})"
        );
        let balance_history_after: BTreeMap<String, i64> = v
            .balance_history(vec![], 60)
            .unwrap()
            .into_iter()
            .map(|p| (p.date, p.balance_cents))
            .collect();
        assert_same_on_shared_dates(
            &balance_history_after,
            &balance_history_before,
            "balance_history(all)",
        );
        let depot_history_after: BTreeMap<String, (i64, u32, u32)> = v
            .depot_value_history(vec![], 60)
            .unwrap()
            .into_iter()
            .map(|p| (p.date, (p.value_cents, p.covered_depots, p.total_depots)))
            .collect();
        assert_same_on_shared_dates(
            &depot_history_after,
            &depot_history_before,
            "depot_value_history(all)",
        );

        // 2. Positive counter-checks: USD bookings DO appear in every companion API.
        //    Budget category USD net: -45_00 (whole) - 50_00 (split part) - 60_00 (orig) + 20_00 (refund) = -135_00
        //    (same net whether refunds are netted or not, because both original and refund share the category).
        let expected_budget_usd = -135_00;
        let cat_other: Vec<(String, i64)> = v
            .category_other_currencies(a.budget_cat, vec![], None, None)
            .unwrap()
            .into_iter()
            .map(|c| (c.currency, c.cents))
            .collect();
        assert_eq!(
            cat_other,
            vec![("USD".into(), expected_budget_usd)],
            "category_other_currencies reflects whole + split + refund USD"
        );
        let all_cat_other = v
            .category_other_currency_totals(
                None,
                None,
                vec![],
                None,
                BookingDirection::All,
                None,
                None,
                vec![],
                false,
            )
            .unwrap();
        let usd_for_cat = |cid: i64| {
            all_cat_other
                .iter()
                .find(|r| r.category_id == cid && r.currency == "USD")
                .map(|r| r.cents)
        };
        // Investment category USD net: -100_00 (Sparplan) - 30_00 (split part) = -130_00.
        let expected_invest_usd = -130_00;
        assert_eq!(usd_for_cat(a.budget_cat), Some(expected_budget_usd));
        assert_eq!(usd_for_cat(a.invest_cat), Some(expected_invest_usd));
        if let Some(parent) = a.budget_parent {
            assert_eq!(
                usd_for_cat(parent),
                Some(expected_budget_usd),
                "parent category rolls up USD child sum"
            );
        }

        // KPI other-currency flows:
        // - invested: 100_00 (Sparplan) + 30_00 (split part) + 3_00 (Round up) = 133_00
        // - consumption: 45_00 (shop) + 300_00 (loan text) + 3*19_99 + 2*29_99 + 50_00 (split)
        //                + 60_00 - 20_00: the refund sits in a Consumption category, so it lowers the
        //                spending also without netting (ADR 0003 rule 1)
        // - income: 250_00 (salary)
        let recurring_usd = 3 * 19_99 + 2 * 29_99;
        let expected_usd_flow = CurrencyFlow {
            currency: "USD".into(),
            consumption_cents: 45_00 + 300_00 + recurring_usd + 50_00 + 40_00,
            invested_cents: 133_00,
            income_cents: 250_00,
        };
        let cflow = |rows: Vec<CurrencyFlow>| -> Vec<(String, i64, i64, i64)> {
            rows.into_iter()
                .map(|f| {
                    (
                        f.currency,
                        f.consumption_cents,
                        f.invested_cents,
                        f.income_cents,
                    )
                })
                .collect()
        };
        let expected_cflow = vec![(
            expected_usd_flow.currency.clone(),
            expected_usd_flow.consumption_cents,
            expected_usd_flow.invested_cents,
            expected_usd_flow.income_cents,
        )];
        assert_eq!(
            cflow(
                v.selection_flow_other_currencies(vec![], None, None, false)
                    .unwrap()
            ),
            expected_cflow,
            "selection_flow_other_currencies reflects USD (net_refunds={net_refunds})"
        );
        assert_eq!(
            cflow(
                v.flow_other_currencies(BookingFilter {
                    respect_in_total: true,
                    ..Default::default()
                })
                .unwrap()
            ),
            expected_cflow,
            "flow_other_currencies reflects USD in totals context"
        );

        // Local API `summary` reports USD separately in `totals` and `by_category`.
        let summary = api_summary(&v, &a.summary_from, &a.summary_to);
        let usd_total = summary["totals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["currency"] == "USD")
            .expect("summary totals contains USD");
        // Local API `summary` always uses stored (un-netted) amounts; the refund in a
        // Consumption category counts against the spending (ADR 0003 rule 1).
        assert_eq!(usd_total["income_cents"].as_i64(), Some(250_00));
        assert_eq!(
            usd_total["expense_cents"].as_i64(),
            Some(45_00 + 100_00 + 3_00 + 300_00 + recurring_usd + 80_00 + 60_00 - 20_00)
        );
        let usd_cat_net = |cid: i64| -> Option<i64> {
            summary["by_category"]
                .as_array()
                .unwrap()
                .iter()
                .find(|c| c["currency"] == "USD" && c["category_id"].as_i64() == Some(cid))
                .and_then(|c| c["net_cents"].as_i64())
        };
        assert_eq!(usd_cat_net(a.budget_cat), Some(expected_budget_usd));
        assert_eq!(usd_cat_net(a.invest_cat), Some(expected_invest_usd));

        // 3. Single USD account selection: uses its own currency everywhere, no `other_currencies`.
        assert!(
            v.selection_flow_other_currencies(vec![usd], None, None, false)
                .unwrap()
                .is_empty()
        );
        assert!(
            v.category_other_currencies(a.budget_cat, vec![usd], None, None)
                .unwrap()
                .is_empty()
        );
        let usd_flow = v.selection_flow(vec![usd], None, None).unwrap();
        assert_eq!(
            flow_tuple(&usd_flow),
            (
                expected_usd_flow.consumption_cents,
                expected_usd_flow.invested_cents,
                expected_usd_flow.income_cents
            )
        );
        let usd_cat_total = v
            .list_categories_filtered(None, None, vec![usd], None, BookingDirection::All)
            .unwrap()
            .into_iter()
            .find(|c| c.id == a.budget_cat)
            .unwrap()
            .total_cents;
        assert_eq!(usd_cat_total, expected_budget_usd);
        let usd_tag_sum = v
            .tag_totals(BookingFilter {
                account_ids: vec![usd],
                ..Default::default()
            })
            .unwrap()
            .into_iter()
            .find(|t| t.tag_id == Some(a.demo_tag))
            .unwrap();
        // 4 tagged USD bookings: whole (-45), split (-80), original (-60), refund (+20) => net -165_00
        assert_eq!(usd_tag_sum.booking_count, 4);
        assert_eq!(usd_tag_sum.sum_cents, -165_00);
        let usd_rec = v.recurring_month(vec![usd], a.year, a.month).unwrap();
        assert_eq!(usd_rec.booked_expense_cents, 19_99);
        assert_eq!(usd_rec.open_expense_cents, 29_99);
    }
}

#[test]
fn foreign_currency_booking_on_eur_account_leaves_balances_and_camt_unchanged() {
    let (v, tmp) = demo_vault("currency-sums-mixed-eur-account");
    let a = Anchors::from_demo(&v);

    let d = today().to_string();
    let camt_before = camt_opbd_clbd(
        &v.camt053_export(Camt053Request {
            account_id: a.giro_id,
            date_from: None,
            date_to: Some(d.clone()),
            booking_ids: None,
            version: CamtVersion::V08,
            created_at: "2026-12-03T10:00:00+01:00".into(),
        })
        .unwrap(),
    );
    let history_before: BTreeMap<String, i64> = v
        .balance_history(vec![a.giro_id], 60)
        .unwrap()
        .into_iter()
        .map(|p| (p.date, p.balance_cents))
        .collect();
    let page_before = v
        .list_transactions(BookingFilter {
            account_ids: vec![a.giro_id],
            with_balances: true,
            ..Default::default()
        })
        .unwrap();
    let eur_running_before: BTreeMap<i64, i64> = page_before
        .running_balances
        .iter()
        .map(|b| (b.booking_id, b.balance_cents))
        .collect();
    let merchant_before = v
        .merchant_history(a.merchant_key.clone(), a.giro_id)
        .unwrap();

    // Insert a booked USD transaction directly onto the EUR bank account (e.g. multi-currency wallet).
    {
        let c = tmp.conn("v.girocrab");
        c.execute(
            "INSERT INTO transactions(account_id, external_id, booking_date, value_date,
                                      amount_cents, currency, counterparty, purpose)
             VALUES (?1, 'fx-on-eur-giro', ?2, ?2, -12345, 'USD', ?3, 'Fremdwährung direkt auf EUR-Konto')",
            params![a.giro_id, d, a.merchant_counterparty],
        )
        .unwrap();
    }

    let camt_after = camt_opbd_clbd(
        &v.camt053_export(Camt053Request {
            account_id: a.giro_id,
            date_from: None,
            date_to: Some(d),
            booking_ids: None,
            version: CamtVersion::V08,
            created_at: "2026-12-03T10:00:00+01:00".into(),
        })
        .unwrap(),
    );
    assert_eq!(camt_after, camt_before, "CAMT.053 OPBD/CLBD unchanged");

    let history_after: BTreeMap<String, i64> = v
        .balance_history(vec![a.giro_id], 60)
        .unwrap()
        .into_iter()
        .map(|p| (p.date, p.balance_cents))
        .collect();
    assert_same_on_shared_dates(
        &history_after,
        &history_before,
        "balance_history unchanged by USD booking on EUR account",
    );

    let page_after = v
        .list_transactions(BookingFilter {
            account_ids: vec![a.giro_id],
            with_balances: true,
            ..Default::default()
        })
        .unwrap();
    let eur_running_after: BTreeMap<i64, i64> = page_after
        .running_balances
        .iter()
        .filter(|b| eur_running_before.contains_key(&b.booking_id))
        .map(|b| (b.booking_id, b.balance_cents))
        .collect();
    assert_eq!(
        eur_running_after, eur_running_before,
        "running balances of every EUR booking unchanged"
    );

    let merchant_after = v
        .merchant_history(a.merchant_key.clone(), a.giro_id)
        .unwrap();
    assert_eq!(
        (
            merchant_after.all.count,
            merchant_after.all.total_cents,
            merchant_after.account.count,
            merchant_after.account.total_cents
        ),
        (
            merchant_before.all.count,
            merchant_before.all.total_cents,
            merchant_before.account.count,
            merchant_before.account.total_cents
        ),
        "merchant_history ignores USD booking on EUR account"
    );
}
