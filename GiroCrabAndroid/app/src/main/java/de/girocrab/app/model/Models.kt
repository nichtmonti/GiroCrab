package de.girocrab.app.model

import java.time.LocalDate

/** Domain models mirroring `girocrab-core` (models.rs). All money values are cents (Long). */

enum class ConnectorKind { FinTS, Comdirect, TradeRepublic, EnableBanking, PayPal, Import, Manual }

enum class AccountKind { Giro, Savings, CreditCard, Depot, Loan, Wallet, Cash }

data class AccountGroup(
    val id: String,
    val name: String,
    val connector: ConnectorKind,
    val colorHex: Long = 0xFF2E7D32,
)

/**
 * Ein Bankzugang des Tresors (Stufe 3, `list_bank_connections`). Die PIN steht bewusst nicht hier:
 * der Kern speichert sie nicht, sie geht bei jedem Abruf in die Sitzung.
 */
data class BankConnection(
    val id: Long,
    /**
     * Der Connector, wie die App ihn kennt; `null` bei Anbietern ohne Gegenstück in der App (etwa
     * Bunq oder Scalable). Die App fasst Anbieter nicht zu einem falschen Namen zusammen.
     */
    val connector: ConnectorKind?,
    /** Was in der Liste steht — auch für Anbieter, die die App nicht führt. */
    val connectorLabel: String,
    /** Name aus dem Tresor; leer, dann steht dort der Anmeldename. */
    val displayName: String,
    val loginName: String,
    val bankCode: String = "",
    /** Unix-Sekunden des letzten Abrufs; `null` heißt: noch nie abgerufen. */
    val lastSyncUnix: Long? = null,
    /** Alle Konten dieses Zugangs sind archiviert. */
    val allAccountsArchived: Boolean = false,
)

data class Account(
    val id: String,
    val groupId: String,
    val bankName: String,
    val name: String,
    val iban: String?,
    val kind: AccountKind,
    val balanceCents: Long,
    val currency: String = "EUR",
    val hidden: Boolean = false,
    /** The core's `inTotal`: false = the account is excluded from overall sums. */
    val includeInTotal: Boolean = true,
    /** Account holder (#587). */
    val holder: String = "",
)

data class SplitPart(
    val categoryId: String?,
    val amountCents: Long,
    val note: String = "",
    /**
     * Die Identität dieses Teils im Kern (#1662), leer für einen neuen Teil. Der Kern hält daran
     * Verknüpfungen (z. B. Erstattungen) fest; ohne sie bekäme bei jedem Speichern jeder Teil eine
     * neue Identität und die Verknüpfung wäre weg.
     */
    val uuid: String = "",
)

data class Booking(
    val id: String,
    val accountId: String,
    val bookingDate: LocalDate,
    val valueDate: LocalDate = bookingDate,
    val amountCents: Long,
    val counterparty: String,
    val purpose: String,
    val reference: String? = null,
    val categoryId: String? = null,
    val categoryByRule: Boolean = false,
    val tagIds: Set<String> = emptySet(),
    val note: String = "",
    val splits: List<SplitPart> = emptyList(),
    val currency: String = "EUR",
    val checked: Boolean = true,
    val documentCount: Int = 0,
    val isTransfer: Boolean = false,
    /** Why the core counts this as a transfer (#2211); `null` for every other booking. */
    val transferCause: TransferCause? = null,
    val transferReason: String = "",
    val counterpartyIban: String = "",
    /** Separate from [purpose] in the core; rules can match it on its own. */
    val bookingText: String = "",
) {
    val isIncome get() = amountCents > 0
}

/**
 * The core's [TransferReason] translated into the app's own vocabulary (#2211).
 *
 * The app does not decide what a transfer is any more: it renders this cause. Keeping the
 * uniffi type out of the UI models is #1429's rule (androidTest stays free of native types).
 */
enum class TransferCause {
    NeutralCategory,
    OwnAccount,
    CardSettlement,
    PaymentServicePair,
    LoanOutsideView,
    TextHint,
}

/**
 * The loaded account whose IBAN matches [iban], ignoring spaces.
 *
 * One rule for two places that must agree: the detail sheet names the target account from it, and
 * the demo transfer takes its cause from it (#2211). [excludeAccountId] drops the booking's own
 * account — it can be neither the target nor the other side of a transfer to itself.
 */
fun ownAccountFor(iban: String, accounts: List<Account>, excludeAccountId: String? = null): Account? {
    val needle = iban.filterNot(Char::isWhitespace)
    if (needle.isEmpty()) return null
    return accounts.firstOrNull { account ->
        account.id != excludeAccountId && account.iban?.filterNot(Char::isWhitespace) == needle
    }
}

data class Category(
    val id: String,
    val name: String,
    val parentId: String? = null,
    val colorHex: Long = 0xFF607D8B,
    val icon: String = "label",
    val monthlyBudgetCents: Long? = null,
    /** Gewählte Rolle in Auswertungen; `null` = von der übergeordneten Kategorie erben (#931). */
    val role: CategoryRole? = null,
    /** Die Rolle, die diese Kategorie beim Erben bekommt — der Kern löst sie auf (#931). */
    val inheritedRole: CategoryRole = CategoryRole.Consumption,
)

/**
 * Die finanzielle Rolle einer Kategorie (ADR 0003, #931) — dieselben sechs Rollen wie im Kern
 * (`CategoryRole` in `models.rs`). Sie entscheidet, wie die Buchungen der Kategorie in
 * Auswertungen zählen; die Beschriftungen liefert der Kern, damit alle Oberflächen dieselben zeigen.
 */
enum class CategoryRole { Consumption, Income, Salary, Investment, Loan, Neutral }

/**
 * Ein Eintrag der Rollenauswahl, so wie der Kern ihn beschriftet (`category_role_choices`, #931).
 * [label] wird unverändert angezeigt — auch der Name der Rolle, von der geerbt wird, steht dort
 * schon drin. Ein zweiter Textbau in Kotlin würde davon abweichen.
 */
data class CategoryRoleChoice(
    val role: CategoryRole?,
    val label: String,
    val selected: Boolean,
)

data class Tag(val id: String, val name: String, val colorHex: Long = 0xFF1976D2)

/**
 * What a rule looks at — exactly the core's `RuleField` (`models.rs`). There is no amount field:
 * amounts are only the signed range below.
 */
enum class RuleField { Any, Counterparty, Purpose, BookingText, Iban }

/**
 * How a rule matches — exactly the core's `MatchKind`. [Keyword] is its keyword list
 * ("REWE|EDEKA|ALDI", also comma or one per line), [Expression] its own search language. None of
 * them is evaluated here: matching, preview and applying are the core's (`preview_rule`,
 * `apply_rules`), because a second engine in Kotlin would slowly disagree with it (#1880).
 */
enum class MatchKind { Keyword, Regex, Expression }

/**
 * A rule in the shape the core stores it (`girocrab_core::Rule`), field for field — no second rule
 * form in the client, the way `Rule` *is* the core type in the Apple client. `id` "0" means "not
 * saved yet"; every other value is the core's id. Saving maps it back one to one
 * ([VaultSnapshotMapper.coreRule]).
 */
data class Rule(
    val id: String,
    val name: String,
    val field: RuleField,
    val matchKind: MatchKind,
    val pattern: String,
    val categoryId: String?,
    val tagIds: Set<String> = emptySet(),
    val enabled: Boolean = true,
    /** Range on the signed amount in cents, like the core: expenses are negative. */
    val minCents: Long? = null,
    val maxCents: Long? = null,
    /** The core's `case_sensitive`; its default is case-insensitive. */
    val caseSensitive: Boolean = false,
    /** Empty means every account, as in the core. */
    val accountIds: Set<String> = emptySet(),
    /** Lower number runs first; the core keeps this across edits. */
    val priority: Int = 0,
    /** How many bookings the rule categorised — filled by `list_rules`, 0 for a fresh rule. */
    val matchCount: Int = 0,
) {
    /** An action is a category or at least one tag; the core has tag-only rules (#580). */
    val hasAction: Boolean get() = categoryId != null || tagIds.isNotEmpty()

    /**
     * The core's `save_rule` refuses any pattern whose `trim()` is empty — for every kind, regex
     * included (`vault/rules.rs`), so the editor must not accept one either (#2311 review).
     * Whitespace *inside* a pattern stays meaningful, which is why the raw pattern is kept.
     */
    val hasCondition: Boolean
        get() = pattern.isNotBlank()
}

/**
 * A standing order as the core stores it. There is no "next date" field in the core: the dates are
 * [firstDate], [lastDate], [execDay] plus [unit]/[every]. Every execution date shown in the UI comes
 * from the core's list_planned_payments ([StandingOrderRun]); the order carries no date the app
 * computed (#1878).
 */
data class StandingOrder(
    val id: String,
    val accountId: String,
    val recipient: String,
    val iban: String,
    val amountCents: Long,
    val purpose: String,
    /** `W` = weeks, `M` = months — the core's `time_unit`. */
    val unit: String,
    /** How many [unit]s lie between two runs (1 = monthly or weekly, 3 = quarterly). */
    val every: Int,
    /** Day of the month the bank executes on; 0 is clamped to day 1, like the core. */
    val execDay: Int,
    /** Start of the order's window ([firstDate] is "seit …"). */
    val firstDate: LocalDate,
    /**
     * End of the order's window as the bank reported it ("bis …"), `null` = open-ended. It is a
     * planned date, so a future value is normal — it is not the last execution that happened.
     */
    val lastDate: LocalDate?,
) {
    /** "wöchentlich", "monatlich", "alle 2 Monate", … */
    val rhythm: String
        get() = when {
            unit == "W" && step == 1 -> "wöchentlich"
            unit == "W" -> "alle $step Wochen"
            step == 1 -> "monatlich"
            step == 3 -> "vierteljährlich"
            step == 12 -> "jährlich"
            else -> "alle $step Monate"
        }

    /** How many [unit]s lie between two runs; a stored 0 counts as one, like the core. */
    private val step: Int get() = maxOf(every, 1)
}

/**
 * What the card may claim when the core reported no run for this order (#1429, 3.2b): ended only
 * once the order's window — the bank's end date — lies strictly before today. An order whose end
 * date is today or later, or an open one without a run in the window, is not called ended — the
 * card says the window is empty.
 * [nextRun] is the core's earliest run for the order from today on, or null when there is none.
 */
fun StandingOrder.noNextRunNote(nextRun: LocalDate?, today: LocalDate): String? = when {
    nextRun != null -> null
    lastDate != null && lastDate.isBefore(today) -> "keine (beendet)"
    else -> "kein Termin im Zeitfenster"
}

/**
 * One execution of a standing order, computed by the core (list_planned_payments).
 * The app never derives these dates itself.
 */
data class StandingOrderRun(
    val orderId: String,
    val date: LocalDate,
)

/** SEPA scheme of a mandate, as the core stores it (`MandateScheme`). */
enum class MandateScheme(val label: String) { Core("CORE"), Cor1("COR1"), B2b("B2B") }

/**
 * A SEPA direct-debit mandate. The fields are the core's `Mandate`: the debtor is the counterpart
 * the money is collected from, the creditor id is the account's own and lives in the collection
 * dialog, not on the mandate. Category `0`/empty has no meaning here — nothing is invented.
 */
data class DirectDebitMandate(
    val id: String,
    val accountId: String,
    val debtorName: String,
    val debtorIban: String,
    val reference: String,
    val signedDate: LocalDate,
    val scheme: MandateScheme,
    val oneOff: Boolean,
    val defaultAmountCents: Long,
    val defaultPurpose: String,
    val note: String,
    val active: Boolean,
    val lastCollected: LocalDate?,
    /** `FRST`, `RCUR` or `OOFF` — what the next collection gets. */
    val nextSequence: String,
)

data class Holding(
    val id: String,
    val accountId: String,
    val name: String,
    val isin: String,
    val quantity: Double,
    val priceCents: Long,
    /** Total purchase cost in EUR cents. */
    val costBasisCents: Long,
    val wkn: String = "",
    /**
     * Currency of [priceCents] and [costBasisCents]. The core reports holdings in the currency of
     * their account, never in the position's own one (#625) — so a EUR amount must not be labelled
     * with the share's native code.
     */
    val quoteCurrency: String = "EUR",
    /** Native currency of the position; "" = same as [quoteCurrency]. */
    val currency: String = "",
    /** Price per unit in [currency]; null when the core has no native figure. */
    val nativePriceCents: Long? = null,
    /** Purchase price per unit in [currency]; null when the core has no native figure. */
    val nativePurchasePriceCents: Long? = null,
    /** Factor from the position's own currency to [quoteCurrency]. */
    val fxRateToEur: Double = 1.0,
) {
    /** Current value in cents of [quoteCurrency]. */
    // Rounded, not truncated: a derived rate (see the mapper) lands on x.9999… often enough that
    // truncating would lose a cent per position (#1429).
    val valueCents get() = kotlin.math.round(quantity * priceCents * fxRateToEur).toLong()
    val gainCents get() = valueCents - costBasisCents
    val gainPct get() = if (costBasisCents > 0) gainCents * 100.0 / costBasisCents else 0.0
    /** Currency to print the native figures in; the account currency when the core has none. */
    val nativeCurrency get() = currency.ifEmpty { quoteCurrency }
}

/**
 * A manual loan as the core stores it (GitHub #36): a loan account whose debt comes from a Stand —
 * the outstanding balance at the end of [anchorDate] — minus the repayments the core links to it,
 * with only the principal share counting once a rate is set.
 *
 * Nothing in this class is calculated here: [remainingCents] and everything below it is the core's
 * `LoanStatus`. The account itself already carries the debt as a negative balance, so every sum has
 * to count the loan once — never the account *and* [remainingCents].
 */
data class ManualLoan(
    /** The loan account; its balance is the core's own figure for the same debt. */
    val accountId: String,
    val name: String,
    /** Original amount for the progress bar; null = not set, the Stand then stands for itself. */
    val originalCents: Long?,
    /** Stand date: repayments booked after this day reduce the balance. */
    val anchorDate: LocalDate,
    /** Outstanding balance at the end of [anchorDate] (positive cents). */
    val anchorBalanceCents: Long,
    /** Nominal rate p.a. in millionths (4.99 % = 49_900); null = no interest. */
    val interestRatePpm: Long?,
    /** Rule syntax that links repayments by itself; "" = none. */
    val matchExpr: String,
    val remainingCents: Long,
    /** Date [remainingCents] refers to: the last counted payment, else [anchorDate]. */
    val asOfDate: LocalDate?,
    val paymentCount: Int,
    val paidCents: Long,
    /** Part of [paidCents] that reduced the debt. */
    val principalCents: Long,
    val interestCents: Long,
    /** Linked bookings on or before the Stand date — shown, not counted. */
    val beforeAnchorCount: Int,
    val lastPaymentCents: Long?,
    val lastPaymentDate: LocalDate?,
    /** Monthly payments still needed at the last payment's amount; null = not known. */
    val monthsLeft: Int?,
) {
    /** Share repaid, 0…1; null while no original amount is stored. */
    val repaid: Double?
        get() = originalCents
            ?.takeIf { it > 0 }
            ?.let { (1.0 - remainingCents.toDouble() / it).coerceIn(0.0, 1.0) }
}

/**
 * The currency most of the money sits in — the one the app adds up in.
 *
 * Account balances arrive in their own currencies and the vault carries no exchange rates for
 * whole accounts, so a total across currencies would be a number without a unit. Everything that
 * sums money uses this currency and reports the rest as not converted instead.
 */
fun VaultSnapshot.primaryCurrency(): String =
    accounts
        .groupBy { it.currency.ifBlank { "EUR" } }
        .mapValues { (_, rows) -> rows.sumOf { kotlin.math.abs(it.balanceCents) } }
        .maxByOrNull { it.value }
        ?.key
        ?: "EUR"

data class TangibleAsset(
    val id: String,
    val name: String,
    val valueCents: Long,
    val acquiredDate: LocalDate,
    val note: String = "",
    /** The account the asset sits in — its balance already contains the value. */
    val accountId: String = "",
)

data class Announcement(
    val id: String,
    val title: String,
    val body: String,
    val date: LocalDate,
    val url: String? = null,
)

/** What the booking list / dashboard is scoped to (sidebar selection). */
sealed interface Scope {
    data object All : Scope
    data class Group(val groupId: String) : Scope
    data class OneAccount(val accountId: String) : Scope
}

enum class Direction { Any, Income, Expense }

data class BookingFilter(
    val direction: Direction = Direction.Any,
    val minCents: Long? = null,
    val maxCents: Long? = null, // compared against |amount|
    val categoryId: String? = null,
    val tagId: String? = null,
    val uncategorizedOnly: Boolean = false,
    val from: LocalDate? = null,
    val to: LocalDate? = null,
) {
    val isActive get() = this != BookingFilter()
}

/** Everything a vault (demo or own) provides. */
data class VaultSnapshot(
    val groups: List<AccountGroup> = emptyList(),
    /** How many bookings the core holds in total; more than [bookings] means a truncated page. */
    val bookingsTotal: Int = 0,
    val accounts: List<Account> = emptyList(),
    val bookings: List<Booking> = emptyList(),
    val categories: List<Category> = emptyList(),
    val tags: List<Tag> = emptyList(),
    val rules: List<Rule> = emptyList(),
    val standingOrders: List<StandingOrder> = emptyList(),
    val standingOrderRuns: List<StandingOrderRun> = emptyList(),
    val mandates: List<DirectDebitMandate> = emptyList(),
    val holdings: List<Holding> = emptyList(),
    val loans: List<ManualLoan> = emptyList(),
    val assets: List<TangibleAsset> = emptyList(),
    val announcements: List<Announcement> = emptyList(),
)
