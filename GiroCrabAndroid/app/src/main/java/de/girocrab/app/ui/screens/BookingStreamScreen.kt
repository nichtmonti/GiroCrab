package de.girocrab.app.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import de.girocrab.app.ui.theme.GiroColors
import de.girocrab.app.ui.theme.LocalGiroColors
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.DoneAll
import androidx.compose.material.icons.filled.Insights
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.TextButton
import androidx.compose.material3.Icon
import androidx.compose.material3.Surface
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import de.girocrab.app.model.Account
import de.girocrab.app.model.AccountKind
import de.girocrab.app.model.AppUiState
import de.girocrab.app.model.Booking
import de.girocrab.app.model.BookingFilter
import de.girocrab.app.model.Category
import de.girocrab.app.model.FlowTotals
import de.girocrab.app.model.ConnectorKind
import de.girocrab.app.model.Direction
import de.girocrab.app.model.Scope
import de.girocrab.app.model.Tag
import de.girocrab.app.model.VaultState
import de.girocrab.app.model.selectionTotals
import java.time.LocalDate
import java.time.YearMonth
import java.time.format.DateTimeFormatter
import java.time.format.TextStyle
import java.util.Locale
import kotlin.math.abs

enum class TimeRange(val label: String) {
    All("Zeitraum"), Days30("30 Tage"), Days90("90 Tage"), ThisYear("Dieses Jahr"), PayPeriod("Gehaltsperiode (15.–14.)");

    fun from(today: LocalDate): LocalDate? = when (this) {
        All -> null
        Days30 -> today.minusDays(30)
        Days90 -> today.minusDays(90)
        ThisYear -> today.withDayOfYear(1)
        PayPeriod -> if (today.dayOfMonth >= 15) today.withDayOfMonth(15) else today.minusMonths(1).withDayOfMonth(15)
    }
}

enum class FlowFilter(val label: String) {
    All("Alle"), Unchecked("Ungeprüft"), Expenses("Ausgaben"), Income("Einnahmen")
}

private val DE: Locale = Locale.GERMANY
private val dayFmt: DateTimeFormatter = DateTimeFormatter.ofPattern("dd.MM.", DE)
private val tabular = FontFamily.Default
private val tnum = androidx.compose.ui.text.TextStyle(fontFeatureSettings = "tnum")

private fun color(hex: Long) = Color(hex)

/** Pure grouping helper: newest month first, subtotals per month. */
data class MonthGroup(val month: YearMonth, val income: Long, val expense: Long, val items: List<Booking>)

fun groupByMonth(bookings: List<Booking>): List<MonthGroup> =
    bookings.groupBy { YearMonth.from(it.bookingDate) }
        .toSortedMap(compareByDescending { it })
        .map { (m, l) ->
            MonthGroup(
                m,
                l.filter { it.amountCents > 0 }.sumOf { it.amountCents },
                l.filter { it.amountCents < 0 }.sumOf { it.amountCents },
                l,
            )
        }

/**
 * Booking stream: balance header, filter bar and month-grouped list.
 *
 * @param bookings pre-filtered by scope/search/filter (AppViewModel.visibleBookings)
 */
/**
 * Text des Split-Abzeichens in der Buchungsliste (#3148). `shownCents` ist der Wert, den der
 * Kern für den gezeigten Teil liefert; ohne ihn bleibt die ehrliche Zählung erhalten.
 */
fun splitBadgeText(booking: de.girocrab.app.model.Booking, masked: Boolean): String {
    val shown = booking.shownCents
    return if (shown != null) {
        "${formatMoney(shown, booking.currency, masked)} von " +
            formatMoney(booking.amountCents, booking.currency, masked)
    } else {
        "${booking.splits.size} Teile"
    }
}

/** Die Ziehgeste darf nur denselben Abruf wie der Kopfzeilen-Knopf auslösen. */
fun pullToRefreshAllowed(
    demoActive: Boolean,
    fetchableInScope: Boolean,
    syncBusy: Boolean,
    saving: Boolean,
): Boolean = !demoActive && fetchableInScope && !syncBusy && !saving

/** Ein Konto ist abrufbar, wenn sein Connector nicht offline/nur importiert ist. */
private fun fetchableAccount(a: Account): Boolean =
    a.connector != null && a.connector != ConnectorKind.Manual && a.connector != ConnectorKind.Import

/** Ob der gewählte Scope mindestens ein abrufbares Konto enthält (wie „Abrufen“ im Kopf). */
fun scopeHasFetchableAccount(
    scope: Scope,
    accounts: List<Account>,
    hasBankConnections: Boolean,
): Boolean = when (scope) {
    is Scope.OneAccount -> accounts.any { it.id == scope.accountId && fetchableAccount(it) }
    is Scope.Group -> accounts.any { it.groupId == scope.groupId && fetchableAccount(it) }
    Scope.All -> hasBankConnections
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BookingStreamScreen(
    state: AppUiState,
    bookings: List<Booking>,
    onSearch: (String) -> Unit,
    onFilter: (BookingFilter) -> Unit,
    onFetch: () -> Unit = {},
    onNewTransfer: () -> Unit = {},
    onOpenBooking: (Booking) -> Unit = {},
    onToggleChecked: (String) -> Unit = {},
    onMarkAllChecked: (List<String>) -> Unit = {},
    selectedIds: Set<String> = emptySet(),
    onToggleSelection: (String) -> Unit = {},
    onClearSelection: () -> Unit = {},
    onApplySuggestion: (bookingId: String, categoryId: String) -> Unit = { _, _ -> },
    onSetCategory: (bookingIds: List<String>, categoryId: String?) -> Unit = { _, _ -> },
    onClearScope: () -> Unit = {},
    onBackToAccounts: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val masked = state.privacyMode
    val selectionActive = selectedIds.isNotEmpty()
    var range by rememberSaveable { mutableStateOf(TimeRange.All) }
    var flow by rememberSaveable { mutableStateOf(FlowFilter.All) }
    var docsOnly by rememberSaveable { mutableStateOf(false) }
    var analytics by rememberSaveable { mutableStateOf(false) }
    var compact by rememberSaveable { mutableStateOf(false) }
    var categoryPickerBookingIds by rememberSaveable(
        stateSaver = listSaver(save = { ids: List<String> -> ids }, restore = { it }),
    ) { mutableStateOf<List<String>>(emptyList()) }
    // Keep the last resolved targets across a transient Loading snapshot so the sheet is not
    // removed from composition (which would reset its saveable search query).
    var lastReadyPickerTargets by remember { mutableStateOf<List<Booking>>(emptyList()) }

    val shown = bookings
        .filter { b ->
            when (flow) {
                FlowFilter.All -> true
                FlowFilter.Unchecked -> !b.checked
                FlowFilter.Expenses -> b.amountCents < 0
                FlowFilter.Income -> b.amountCents > 0
            }
        }
        .filter { !docsOnly || it.documentCount > 0 }
    val groups = remember(shown) { groupByMonth(shown) }
    val data = state.data
    val uncheckedVisible = shown.filter { !it.checked }
    val fetchableInScope = scopeHasFetchableAccount(state.scope, data.accounts, state.bankConnections.isNotEmpty())
    // onFetch dispatched async; latch synchronously so a second pull before state.syncBusy
    // flips cannot start a duplicate fetch.
    var refreshLatched by remember { mutableStateOf(false) }
    LaunchedEffect(state.syncBusy, refreshLatched) { if (!state.syncBusy) refreshLatched = false }

    Column(modifier.fillMaxSize()) {
    PullToRefreshBox(
        isRefreshing = state.syncBusy || refreshLatched,
        onRefresh = {
            if (!refreshLatched && pullToRefreshAllowed(
                    demoActive = state.demoActive,
                    fetchableInScope = fetchableInScope,
                    syncBusy = state.syncBusy,
                    saving = state.saving,
                )
            ) {
                refreshLatched = true
                onFetch()
            }
        },
        modifier = Modifier.fillMaxWidth().weight(1f),
    ) {
    LazyColumn(
        Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        item {
            BalanceHeaderCard(
                state = state,
                masked = masked,
                onFetch = onFetch,
                onNewTransfer = onNewTransfer,
                onMarkAllChecked = if (uncheckedVisible.isEmpty()) null else {
                    { onMarkAllChecked(uncheckedVisible.map { it.id }) }
                },
                onClearScope = onClearScope,
                onBackToAccounts = onBackToAccounts,
            )
        }
        // Keyset paging reads every page at unlock (#1429, 3.3). A mismatch can still happen if
        // the core's count moved during the read; saying so is the point, because a silently cut
        // list looks like the vault holds no more than this.
        if (data.bookingsTotal > data.bookings.size) {
            item {
                Surface(
                    color = MaterialTheme.colorScheme.secondaryContainer,
                    shape = MaterialTheme.shapes.small,
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp),
                ) {
                    Text(
                        "Es werden die ersten ${data.bookings.size} von ${data.bookingsTotal} Buchungen " +
                            "angezeigt. Die vollständige Liste folgt mit dem Blättern.",
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.padding(10.dp),
                    )
                }
            }
        }
        item {
            FilterBar(
                compact = compact,
                onCompact = { compact = it; onClearSelection() },
                search = state.search,
                onSearch = onSearch,
                range = range,
                onRange = {
                    range = it
                    onClearSelection()
                    onFilter(state.filter.copy(from = it.from(LocalDate.now()), to = null))
                },
                flow = flow,
                onFlow = {
                    flow = it
                    onClearSelection()
                    onFilter(
                        state.filter.copy(
                            direction = when (it) {
                                FlowFilter.Expenses -> Direction.Expense
                                FlowFilter.Income -> Direction.Income
                                else -> Direction.Any
                            },
                        ),
                    )
                },
                categories = data.categories,
                categoryId = state.filter.categoryId,
                onCategory = { onFilter(state.filter.copy(categoryId = it)) },
                tags = data.tags,
                tagId = state.filter.tagId,
                onTag = { onFilter(state.filter.copy(tagId = it)) },
                docsOnly = docsOnly,
                onDocs = { docsOnly = it; onClearSelection() },
                analytics = analytics,
                onAnalytics = { analytics = it; onClearSelection() },
                count = shown.size,
            )
        }
        item {
            Column {
                AnimatedVisibility(analytics) {
                    AnalyticsPanel(
                        shown, data.categories, masked, state.flowTotals,
                        demo = state.vaultState == VaultState.Demo,
                        loading = state.vaultState == VaultState.Own && state.flowTotalsLoading,
                    )
                }
            }
        }
        if (groups.isEmpty()) {
            item {
                Text(
                    if (state.search.isEmpty()) "Konto abrufen oder anderen Zeitraum wählen." else "Nichts gefunden.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(24.dp),
                )
            }
        }
        groups.forEach { g ->
            item(key = "h_${g.month}") { MonthHeader(g, masked) }
            items(g.items, key = { it.id }) { b ->
                val suggestion = state.categorySuggestions[b.id]
                val suggestedCategory = suggestion?.let { s ->
                    data.categories.firstOrNull { it.id == s.categoryId }
                }
                BookingRow(
                    booking = b,
                    category = data.categories.firstOrNull { it.id == b.categoryId },
                    suggestedCategory = suggestedCategory,
                    unchecked = !b.checked,
                    hasDocument = b.documentCount > 0,
                    masked = masked,
                    compact = compact,
                    selected = b.id in selectedIds,
                    selectionActive = selectionActive,
                    onToggleChecked = { onToggleChecked(b.id) },
                    onApplySuggestion = { catId -> onApplySuggestion(b.id, catId) },
                    onPickCategory = {
                        if (b.splits.isNotEmpty()) onOpenBooking(b)
                        else categoryPickerBookingIds = listOf(b.id)
                    },
                    onClick = {
                        // Normal mode matches iOS (single tap opens detail sheet); in Android's
                        // long-press multi-selection mode, single tap intentionally toggles
                        // selection so users can pick multiple rows for SelectionSummaryBar.
                        when (bookingRowTapAction(selectionActive)) {
                            BookingRowTapAction.ToggleSelection -> onToggleSelection(b.id)
                            BookingRowTapAction.OpenDetail -> onOpenBooking(b)
                        }
                    },
                    onLongClick = { onToggleSelection(b.id) },
                    onOpen = { onOpenBooking(b) },
                )
            }
        }
    }
    }
    if (selectionActive) {
        val eligibleForCategory = data.bookings.filter { it.id in selectedIds && it.splits.isEmpty() }.map { it.id }
        val categorizeLabel = selectionCategorizeButtonLabel(eligibleForCategory.size, selectedIds.size)
        SelectionSummaryBar(
            state = state,
            selectedIds = selectedIds,
            masked = masked,
            onClearSelection = onClearSelection,
            categorizeLabel = categorizeLabel,
            onCategorizeSelection = if (eligibleForCategory.isNotEmpty()) {
                // Die ursprüngliche Auswahl behalten: wird ein zuvor ungesplittetes Mitglied
                // während des offenen Pickers gesplittet, erkennt die Auflösung die
                // Mehrfachauswahl und schließt das Sheet, statt zur Detailansicht zu springen.
                { categoryPickerBookingIds = selectedIds.toList() }
            } else null,
            modifier = Modifier,
        )
    }
    val pickerResolution = if (categoryPickerBookingIds.isNotEmpty()) {
        resolveCategoryPickerTargets(categoryPickerBookingIds, data.bookings, state.loading)
    } else null

    LaunchedEffect(pickerResolution) {
        when (pickerResolution) {
            is CategoryPickerResolution.RedirectToSplitDetail -> {
                lastReadyPickerTargets = emptyList()
                categoryPickerBookingIds = emptyList()
                onOpenBooking(pickerResolution.booking)
            }
            CategoryPickerResolution.Empty -> {
                lastReadyPickerTargets = emptyList()
                categoryPickerBookingIds = emptyList()
            }
            is CategoryPickerResolution.Ready -> {
                lastReadyPickerTargets = pickerResolution.targets
            }
            CategoryPickerResolution.Loading,
            null,
            -> Unit
        }
    }

    val sheetTargets = when (val r = pickerResolution) {
        is CategoryPickerResolution.Ready -> r.targets
        CategoryPickerResolution.Loading -> lastReadyPickerTargets
        else -> emptyList()
    }
    if (sheetTargets.isNotEmpty()) {
        val targets = sheetTargets
        val distinctAssigned = targets.map { it.categoryId }.toSet()
        val single = targets.singleOrNull()
        val suggested = if (single != null && single.categoryId == null) {
            state.categorySuggestions[single.id]?.let { s ->
                data.categories.firstOrNull { it.id == s.categoryId }
            }
        } else null
        QuickCategoryPickerSheet(
            categories = data.categories,
            currentCategoryId = if (distinctAssigned.size == 1) distinctAssigned.first() else null,
            suggestedCategory = suggested,
            targetCount = targets.size,
            canRemove = targets.any { it.categoryId != null },
            onPick = { picked ->
                onSetCategory(targets.map { it.id }, picked)
                lastReadyPickerTargets = emptyList()
                categoryPickerBookingIds = emptyList()
            },
            onDismiss = {
                lastReadyPickerTargets = emptyList()
                categoryPickerBookingIds = emptyList()
            },
        )
    }
    }
}

@OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)
@Composable
fun BalanceHeaderCard(
    state: AppUiState,
    masked: Boolean,
    onFetch: () -> Unit,
    onNewTransfer: () -> Unit,
    onMarkAllChecked: (() -> Unit)? = null,
    onClearScope: () -> Unit = {},
    onBackToAccounts: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val data = state.data
    val account: Account? = state.selectedAccountId?.let { id -> data.accounts.firstOrNull { it.id == id } }
    val title = when (val s = state.scope) {
        Scope.All -> "Alle Konten"
        is Scope.Group -> data.groups.firstOrNull { it.id == s.groupId }?.name ?: "Gruppe"
        is Scope.OneAccount -> account?.name ?: "Konto"
    }
    val subtitle = when {
        account != null -> listOfNotNull(account.bankName, account.iban?.let { maskIban(it, masked) }).joinToString(" · ")
        else -> "${state.scopedAccountIds.size} Konten"
    }
    var liquid by rememberSaveable { mutableStateOf(false) }
    // Abrufen gibt es nur, wenn es etwas abzurufen gibt — kein Demo-Tresor und mindestens ein
    // abrufbares Konto im gewählten Scope. Das Konto entscheidet über seinen eigenen Connector:
    // eine Gruppe kann Konten verschiedener Banken und Offline-Konten mischen (dann ist der
    // Gruppen-Connector Manual, die Bankkonten darin sind aber sehr wohl abrufbar).
    val fetchableInScope = scopeHasFetchableAccount(state.scope, data.accounts, state.bankConnections.isNotEmpty())
    val canFetch = !state.demoActive && fetchableInScope
    val showLiquid = liquid && state.scope == Scope.All
    val shownCents = if (showLiquid) {
        data.accounts.filter { it.id in state.scopedAccountIds && it.kind == AccountKind.Giro }.sumOf { it.balanceCents }
    } else state.totalBalanceCents
    Column(modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (state.scope != Scope.All && onBackToAccounts != null) {
                IconButton(onClick = onBackToAccounts) {
                    Icon(
                        Icons.AutoMirrored.Filled.ArrowBack,
                        contentDescription = "Zurück zu Konten",
                        modifier = Modifier.size(20.dp),
                    )
                }
                Spacer(Modifier.width(4.dp))
            }
            Text(
                "$title · $subtitle",
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.SemiBold,
                color = if (state.scope == Scope.All) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            if (state.scope == Scope.All) {
                Spacer(Modifier.width(8.dp))
                Surface(
                    onClick = { liquid = !liquid },
                    shape = RoundedCornerShape(50),
                    color = MaterialTheme.colorScheme.primary.copy(alpha = if (showLiquid) 0.28f else GiroColors.SelectionAlpha),
                ) {
                    Text(
                        (if (showLiquid) "Verfügbar" else "Gesamtvermögen") + " ▾",
                        Modifier.padding(horizontal = 10.dp, vertical = 3.dp),
                        style = MaterialTheme.typography.labelMedium,
                    )
                }
            } else {
                Spacer(Modifier.width(8.dp))
                Surface(
                    onClick = onClearScope,
                    shape = RoundedCornerShape(50),
                    color = MaterialTheme.colorScheme.primary.copy(alpha = GiroColors.SelectionAlpha),
                    contentColor = MaterialTheme.colorScheme.primary,
                ) {
                    Row(
                        Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Text(
                            "Alle Konten",
                            style = MaterialTheme.typography.labelMedium,
                            fontWeight = FontWeight.Medium,
                            maxLines = 1,
                        )
                        Icon(
                            Icons.Filled.Close,
                            contentDescription = "Kontofilter aufheben",
                            modifier = Modifier.size(14.dp),
                        )
                    }
                }
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                formatMoney(shownCents, masked = masked),
                style = MaterialTheme.typography.titleLarge.copy(fontFeatureSettings = "tnum"),
                fontFamily = tabular,
                fontWeight = FontWeight.Bold,
                maxLines = 1,
                modifier = Modifier.weight(1f),
            )
            if (canFetch) {
                HeaderPill("Abrufen", Icons.Filled.Sync, filled = true, onClick = onFetch)
                Spacer(Modifier.width(6.dp))
            }
            if (onMarkAllChecked != null) {
                HeaderPill("Alle als gelesen", Icons.Filled.DoneAll, filled = false, onClick = onMarkAllChecked)
                Spacer(Modifier.width(6.dp))
            }
            HeaderPill("Überweisen", Icons.AutoMirrored.Filled.Send, filled = false, onClick = onNewTransfer)
        }
    }
}

@Composable
private fun HeaderPill(label: String, icon: androidx.compose.ui.graphics.vector.ImageVector, filled: Boolean, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(50),
        color = if (filled) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.primary.copy(alpha = GiroColors.SelectionAlpha),
        contentColor = if (filled) Color.White else MaterialTheme.colorScheme.primary,
    ) {
        Row(Modifier.padding(horizontal = 10.dp, vertical = 5.dp), verticalAlignment = Alignment.CenterVertically) {
            Icon(icon, null, Modifier.size(14.dp))
            Spacer(Modifier.width(4.dp))
            Text(label, style = MaterialTheme.typography.labelMedium, maxLines = 1)
        }
    }
}

private fun maskIban(iban: String, masked: Boolean): String =
    if (masked) "•••• •••• ${iban.takeLast(4)}" else iban.chunked(4).joinToString(" ")

@Composable
private fun FilterBar(
    compact: Boolean,
    onCompact: (Boolean) -> Unit,
    search: String,
    onSearch: (String) -> Unit,
    range: TimeRange,
    onRange: (TimeRange) -> Unit,
    flow: FlowFilter,
    onFlow: (FlowFilter) -> Unit,
    categories: List<Category>,
    categoryId: String?,
    onCategory: (String?) -> Unit,
    tags: List<Tag>,
    tagId: String?,
    onTag: (String?) -> Unit,
    docsOnly: Boolean,
    onDocs: (Boolean) -> Unit,
    analytics: Boolean,
    onAnalytics: (Boolean) -> Unit,
    count: Int,
) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(0.dp)) {
        androidx.compose.foundation.text.BasicTextField(
            value = search,
            onValueChange = onSearch,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp).height(34.dp),
            singleLine = true,
            textStyle = MaterialTheme.typography.bodyMedium.copy(color = MaterialTheme.colorScheme.onSurface),
            cursorBrush = androidx.compose.ui.graphics.SolidColor(MaterialTheme.colorScheme.primary),
            decorationBox = { inner ->
                Surface(shape = RoundedCornerShape(50), color = MaterialTheme.colorScheme.surfaceVariant) {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Filled.Search, null, Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                        Spacer(Modifier.width(8.dp))
                        Box(Modifier.weight(1f), contentAlignment = Alignment.CenterStart) {
                            if (search.isEmpty()) {
                                Text("Suchen", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                            }
                            inner()
                        }
                        if (search.isNotEmpty()) {
                            IconButton({ onSearch("") }, Modifier.size(28.dp)) { Icon(Icons.Filled.Close, "Suche löschen", Modifier.size(16.dp)) }
                        }
                    }
                }
            },
        )
        LazyRow(
            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
            contentPadding = PaddingValues(horizontal = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            item { DropdownChip(range.label, TimeRange.entries.map { it.label to { onRange(it) } }, selected = range != TimeRange.All) }
            item { DropdownChip(flow.label, FlowFilter.entries.map { it.label to { onFlow(it) } }, selected = flow != FlowFilter.All) }
            item {
                val cat = categories.firstOrNull { it.id == categoryId }
                DropdownChip(
                    cat?.name ?: "Kategorie",
                    listOf("Alle Kategorien" to { onCategory(null) }) + categories.map { c -> c.name to { onCategory(c.id) } },
                    selected = cat != null,
                )
            }
            item {
                FilterChip(
                    selected = analytics,
                    onClick = { onAnalytics(!analytics) },
                    label = { Text("Analysen", Modifier.padding(horizontal = 6.dp)) },
                    modifier = Modifier.height(30.dp),
                    leadingIcon = { Icon(Icons.Filled.Insights, null, Modifier.size(16.dp)) },
                )
            }
            item {
                FilterChip(selected = compact, onClick = { onCompact(!compact) }, label = { Text("Kompakt", Modifier.padding(horizontal = 6.dp)) }, modifier = Modifier.height(30.dp))
            }
            items(tags, key = { it.id }) { t ->
                FilterChip(
                    selected = tagId == t.id,
                    onClick = { onTag(if (tagId == t.id) null else t.id) },
                    label = { Text("#${t.name}", Modifier.padding(horizontal = 6.dp)) },
                    modifier = Modifier.height(30.dp),
                )
            }
            item {
                FilterChip(
                    selected = docsOnly,
                    onClick = { onDocs(!docsOnly) },
                    label = { Text("Dokumente", Modifier.padding(horizontal = 6.dp)) },
                    modifier = Modifier.height(30.dp),
                    leadingIcon = { Icon(Icons.Filled.AttachFile, null, Modifier.size(16.dp)) },
                )
            }
        }
    }
}

@Composable
private fun DropdownChip(label: String, options: List<Pair<String, () -> Unit>>, selected: Boolean) {
    var open by remember { mutableStateOf(false) }
    Box {
        AssistChip(
            onClick = { open = true },
            label = { Text(label, Modifier.padding(horizontal = 6.dp), maxLines = 1) },
            modifier = Modifier.height(30.dp),
            trailingIcon = { Icon(Icons.Filled.ArrowDropDown, null, Modifier.size(16.dp)) },
            border = if (selected) androidx.compose.material3.AssistChipDefaults.assistChipBorder(
                enabled = true, borderColor = MaterialTheme.colorScheme.primary,
            ) else androidx.compose.material3.AssistChipDefaults.assistChipBorder(enabled = true),
        )
        DropdownMenu(open, { open = false }) {
            options.forEach { (text, action) ->
                DropdownMenuItem(text = { Text(text) }, onClick = { open = false; action() })
            }
        }
    }
}

// A failed core request must never turn own-account transfers into income and expense.
internal fun streamTotals(bookings: List<Booking>, demo: Boolean, core: FlowTotals?): FlowTotals? {
    if (!demo) return core
    return FlowTotals(
        incomeCents = bookings.filter { it.amountCents > 0 }.sumOf { it.amountCents },
        expenseCents = bookings.filter { it.amountCents < 0 }.sumOf { -it.amountCents },
    )
}

@Composable
private fun AnalyticsPanel(
    bookings: List<Booking>,
    categories: List<Category>,
    masked: Boolean,
    flowTotals: FlowTotals?,
    demo: Boolean,
    loading: Boolean,
) {
    val totals = streamTotals(bookings, demo, flowTotals)
    val top = bookings.filter { it.amountCents < 0 }
        .groupBy { it.categoryId }
        .mapValues { -it.value.sumOf { b -> b.amountCents } }
        .entries.sortedByDescending { it.value }.take(5)
    Card(
        Modifier.fillMaxWidth().padding(12.dp),
        shape = MaterialTheme.shapes.medium,
        colors = androidx.compose.material3.CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surface),
        border = androidx.compose.foundation.BorderStroke(1.dp, MaterialTheme.colorScheme.outline),
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            if (loading) {
                Text(
                    "Einnahmen und Ausgaben werden geladen …",
                    style = MaterialTheme.typography.bodyMedium,
                )
            } else if (totals == null) {
                Text("Einnahmen und Ausgaben sind nicht verfügbar.", style = MaterialTheme.typography.bodyMedium)
            } else {
                SumRow("Einnahmen", totals.incomeCents, masked)
                SumRow("Ausgaben", totals.expenseCents, masked)
                SumRow("Saldo", totals.incomeCents - totals.expenseCents, masked)
            }
            if (!demo && !loading && totals != null) {
                Text(
                    "Kernsummen für die gewählten Konten und den Zeitraum, ohne Chip- und Dokumentfilter",
                    style = MaterialTheme.typography.bodySmall,
                )
            }
            if (top.isNotEmpty()) {
                Text("Top-Kategorien", style = MaterialTheme.typography.labelLarge, modifier = Modifier.padding(top = 6.dp))
                val max = top.first().value.coerceAtLeast(1)
                top.forEach { (id, cents) ->
                    val c = categories.firstOrNull { it.id == id }
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(c?.name ?: "Ohne Kategorie", Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis, fontSize = MaterialTheme.typography.bodySmall.fontSize)
                        Box(
                            Modifier.width((90f * cents / max).dp.coerceAtLeast(2.dp)).size(width = 90.dp, height = 6.dp)
                                .clip(RoundedCornerShape(3.dp)).background(color(c?.colorHex ?: 0xFF9E9E9E)),
                        )
                        Text(formatMoney(cents, masked = masked), Modifier.width(90.dp), fontFamily = tabular, style = tnum, fontSize = MaterialTheme.typography.bodySmall.fontSize)
                    }
                }
            }
        }
    }
}

@Composable
private fun SumRow(label: String, cents: Long, masked: Boolean) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = MaterialTheme.typography.bodyMedium)
        Text(formatMoney(cents, masked = masked), fontFamily = tabular, style = tnum, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun MonthHeader(g: MonthGroup, masked: Boolean) {
    Row(
        Modifier.fillMaxWidth().height(26.dp).background(MaterialTheme.colorScheme.surface).padding(start = 10.dp, end = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            "${g.month.month.getDisplayName(TextStyle.FULL, DE)} ${g.month.year}",
            Modifier.weight(1f),
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.Bold,
        )
        Text(formatMoney(g.income, masked = masked), fontFamily = tabular, style = tnum, fontSize = MaterialTheme.typography.labelMedium.fontSize, color = LocalGiroColors.current.positive)
        Spacer(Modifier.width(10.dp))
        Text(formatMoney(g.expense, masked = masked), fontFamily = tabular, style = tnum, fontSize = MaterialTheme.typography.labelMedium.fontSize, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun BookingRow(
    booking: Booking,
    category: Category?,
    suggestedCategory: Category?,
    unchecked: Boolean,
    hasDocument: Boolean,
    masked: Boolean,
    compact: Boolean,
    selected: Boolean,
    selectionActive: Boolean,
    onToggleChecked: () -> Unit,
    onApplySuggestion: (String) -> Unit,
    onPickCategory: () -> Unit,
    onClick: () -> Unit,
    onLongClick: () -> Unit,
    onOpen: () -> Unit,
) {
    // iOS: merchant name, else booking text; the purpose line is the cleaned text.
    val titleLine = bookingListTitle(booking)
    val purposeLine = bookingPurposeLine(booking)
    Row(
        Modifier.fillMaxWidth()
            .combinedClickable(onClick = onClick, onLongClick = onLongClick)
            .background(
                if (selected) MaterialTheme.colorScheme.primary.copy(alpha = 0.14f)
                else Color.Transparent,
            )
            .padding(start = 10.dp, end = 12.dp, top = 4.dp, bottom = 4.dp),
        verticalAlignment = Alignment.Top,
    ) {
        Box(Modifier.padding(end = 8.dp).clickable(onClick = if (selectionActive) onClick else onToggleChecked)) {
            Surface(
                modifier = Modifier.size(32.dp),
                shape = CircleShape,
                color = if (selected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondaryContainer,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Text(
                        if (selected) "✓" else if (masked) "••" else if (titleLine.isEmpty()) "?" else merchantInitials(titleLine),
                        style = MaterialTheme.typography.labelLarge,
                        fontSize = MaterialTheme.typography.bodySmall.fontSize,
                        color = if (selected) Color.White else MaterialTheme.colorScheme.onSecondaryContainer,
                    )
                }
            }
            if (unchecked) Box(Modifier.align(Alignment.TopEnd).size(9.dp).clip(CircleShape).background(MaterialTheme.colorScheme.primary))
        }
        Column(Modifier.weight(1f).padding(end = 8.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                if (masked) "••••••" else titleLine,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
            Row(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(booking.bookingDate.format(dayFmt), fontSize = MaterialTheme.typography.labelSmall.fontSize, maxLines = 1, color = MaterialTheme.colorScheme.onSurfaceVariant)
                if (category != null) {
                    Text(
                        category.name,
                        fontSize = MaterialTheme.typography.labelSmall.fontSize,
                        maxLines = 1,
                        color = color(category.colorHex),
                        modifier = Modifier.clip(RoundedCornerShape(50))
                            .background(color(category.colorHex).copy(alpha = 0.15f))
                            .padding(vertical = 1.dp, horizontal = 6.dp),
                    )
                } else {
                    Text(
                        "Ohne Kategorie",
                        fontSize = MaterialTheme.typography.labelSmall.fontSize,
                        maxLines = 1,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    if (suggestedCategory != null) {
                        Text(
                            "⟲ ${suggestedCategory.name}",
                            fontSize = MaterialTheme.typography.labelSmall.fontSize,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            color = MaterialTheme.colorScheme.primary,
                            modifier = Modifier.clip(RoundedCornerShape(50))
                                .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.12f))
                                .clickable { if (selectionActive) onClick() else onApplySuggestion(suggestedCategory.id) }
                                .padding(vertical = 1.dp, horizontal = 6.dp),
                        )
                    }
                }
                if (booking.splits.isNotEmpty()) {
                    Text(
                        "⑂ " + splitBadgeText(booking, masked),
                        fontSize = MaterialTheme.typography.labelSmall.fontSize,
                        maxLines = 1,
                        color = MaterialTheme.colorScheme.secondary,
                        modifier = Modifier.clip(RoundedCornerShape(50))
                            .background(MaterialTheme.colorScheme.secondary.copy(alpha = 0.12f))
                            .clickable(onClick = if (selectionActive) onClick else onOpen)
                            .padding(vertical = 1.dp, horizontal = 6.dp),
                    )
                }
                if (hasDocument) Icon(Icons.Filled.AttachFile, "Dokument", Modifier.size(14.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                if (purposeLine.isNotBlank()) {
                    Text(
                        if (masked) "••••••••••" else purposeLine,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
            }
        }
        Text(
            formatMoney(booking.amountCents, booking.currency, masked),
            fontFamily = tabular, style = tnum,
            fontWeight = FontWeight.Medium,
            color = if (booking.amountCents > 0) LocalGiroColors.current.positive else MaterialTheme.colorScheme.onSurface,
            maxLines = 1,
            softWrap = false,
        )
    }
}

@Composable
private fun SelectionSummaryBar(
    state: AppUiState,
    selectedIds: Set<String>,
    masked: Boolean,
    onClearSelection: () -> Unit,
    categorizeLabel: String = "Kategorie",
    onCategorizeSelection: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val selected = state.data.bookings.filter { it.id in selectedIds }
    val kpi = state.selectionKpi
    val totals = selectionTotals(selected, kpi, kpi?.complete == true)
    Surface(
        modifier = modifier.fillMaxWidth(),
        color = MaterialTheme.colorScheme.surfaceVariant,
        tonalElevation = 3.dp,
        shadowElevation = 6.dp,
    ) {
        Column(
            Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    "${selectedIds.size} Buchungen ausgewählt",
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.weight(1f),
                )
                if (onCategorizeSelection != null) {
                    TextButton(onClick = onCategorizeSelection) { Text(categorizeLabel) }
                }
                TextButton(onClick = onClearSelection) { Text("Fertig") }
            }
            totals.forEach { t ->
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text(t.currency, style = MaterialTheme.typography.labelMedium)
                        Text(
                            formatMoney(t.amountCents, t.currency, masked),
                            fontFamily = tabular,
                            style = tnum,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                    if (t.incomeCents != null && t.expenseCents != null) {
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("Einnahmen", style = MaterialTheme.typography.bodySmall)
                            Text(
                                formatMoney(t.incomeCents, t.currency, masked),
                                fontFamily = tabular,
                                style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                            )
                        }
                        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                            Text("Ausgaben", style = MaterialTheme.typography.bodySmall)
                            Text(
                                formatMoney(t.expenseCents, t.currency, masked),
                                fontFamily = tabular,
                                style = MaterialTheme.typography.bodySmall.copy(fontFeatureSettings = "tnum"),
                            )
                        }
                    }
                }
            }
        }
    }
}

/** Two-letter initials of a merchant name, e.g. "LI" for LIDL, "RE" for REWE. */
private fun merchantInitials(name: String): String {
    val words = name.trim().split(Regex("\\s+")).filter { w -> w.any { it.isLetterOrDigit() } }
    val letters = when {
        words.isEmpty() -> return "—"
        words.size == 1 -> words[0].filter { it.isLetterOrDigit() }.take(2)
        else -> words.take(2).map { w -> w.first { it.isLetterOrDigit() } }.joinToString("")
    }
    return letters.uppercase()
}

/**
 * Action for a single tap on a booking row in [BookingStreamScreen].
 *
 * Outside selection mode (`selectionActive == false`), a single tap opens `BookingDetailSheet`,
 * matching iOS `BookingListView.swift:selectRow()` (`model.showBookingSheet = true`).
 *
 * Intentional Android divergence when `selectionActive == true`: unlike iOS (which has no touch
 * multi-selection mode and always replaces selection and opens the detail sheet), Android enters
 * multi-selection via long-press (`SelectionSummaryBar`) because touch devices lack macOS
 * ⌘/⇧-click modifiers. While selection mode is active, single tap toggles the tapped row in the
 * selection instead of opening the detail sheet; "Fertig" or Back exits selection mode.
 */
internal enum class BookingRowTapAction {
    OpenDetail,
    ToggleSelection,
}

internal fun bookingRowTapAction(selectionActive: Boolean): BookingRowTapAction =
    if (selectionActive) BookingRowTapAction.ToggleSelection
    else BookingRowTapAction.OpenDetail
