package de.girocrab.app.model

import android.content.Intent
import android.net.Uri
import androidx.lifecycle.ViewModelProvider
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import de.girocrab.app.MainActivity
import de.girocrab.app.security.OwnVault
import de.girocrab.app.security.TransferRequest
import de.girocrab.app.security.TransferRun
import java.io.File
import de.girocrab.app.model.Category
import de.girocrab.app.model.CategoryRole
import de.girocrab.app.model.CategoryRoleChoice
import de.girocrab.app.security.ChallengeKind
import de.girocrab.app.security.SyncChallenge
import de.girocrab.app.security.SyncRun
import de.girocrab.app.security.SyncStep
import de.girocrab.app.security.SyncSummary
import java.time.LocalDate
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import uniffi.girocrab_core.TransactionSplit as CoreSplit
import uniffi.girocrab_core.TransactionSplitInput as CoreSplitInput
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/**
 * The write path of #1430: the editor's calls go to the core, and what the screen shows afterwards
 * is the vault's own answer, not an optimistic copy — the Apple client does the same and reloads
 * after every edit (`AppModel+Editing.swift`, `reloadAll`).
 *
 * The fake answers every write with a snapshot that differs from what the ViewModel would have
 * shown on its own, so a test can tell "the reload was adopted" from "the local edit stayed".
 */
/** Ein Kern-Bankzugang für die Fakes; auf Dateiebene, damit auch die verschachtelte `RecordingVault` ihn nutzt. */
private fun coreBank(id: Long, loginName: String, displayName: String) =
    uniffi.girocrab_core.BankConnection(
        id = id,
        connector = uniffi.girocrab_core.ConnectorKind.FIN_TS_GENERIC,
        displayName = displayName,
        loginName = loginName,
        bankCode = "",
        sfSymbol = "",
        lastSyncUnix = null,
        allAccountsArchived = false,
    )

/** Eine Bankfrage für die Abruf-Tests; auf Dateiebene, damit der Fake sie nicht braucht. */
private fun syncChallenge(kind: ChallengeKind, pollSeconds: Int = 1) = SyncChallenge(
    kind = kind,
    title = "Bitte bestätigen",
    message = "Demo: Eine Push-Nachricht wurde gesendet.",
    methodName = "pushTAN",
    redirectUrl = null,
    image = null,
    expiresInSeconds = 300,
    pollIntervalSeconds = pollSeconds,
)

@RunWith(AndroidJUnit4::class)
class AppViewModelWriteTest {

    /** Records the calls, applies [answer] to the stored snapshot and reports a failure on [failOn]. */
    private class RecordingVault(
        private val answer: (String) -> VaultSnapshot = { VaultSnapshot() },
        private val failOn: String? = null,
        private val beforeWriteBackup: () -> Unit = {},
    ) : OwnVault {
        val calls = mutableListOf<String>()
        var reloads = 0
            private set
        private var stored = VaultSnapshot()

        override val accountCount: Int get() = 0
        override val accountNames: List<String> get() = emptyList()
        var backupPath: String? = null
        var backupPassword: String? = null
        var restorePath: String? = null
        var restorePassword: String? = null

        override fun writeBackup(destPath: String, password: String) {
            if (failOn == "writeBackup") throw IllegalStateException("Schreibfehler im Test")
            backupPath = destPath
            backupPassword = password
            beforeWriteBackup()
            File(destPath).writeText("Test-Sicherung")
        }

        override fun restoreBackup(backupPath: String, password: String) {
            if (failOn == "restoreBackup") throw IllegalArgumentException("falsches Passwort")
            restorePath = backupPath
            restorePassword = password
        }
        override fun createOfflineAccount(name: String, kind: String, currency: String, openingCents: Long) = 0L
        override fun beginTransfer(request: TransferRequest, secret: String, demo: Boolean): TransferRun =
            throw UnsupportedOperationException("Überweisungen laufen hier nicht über den Kern")

        override fun checkpoint() = Unit
        override fun close() = Unit

        override fun snapshot(): VaultSnapshot {
            reloads++
            return stored
        }

        private fun write(call: String) {
            calls += call
            if (failOn != null && call.startsWith(failOn)) throw IllegalStateException("Schreibfehler im Test")
            stored = answer(call)
        }

        override fun seedDemoData(): Int = 0
        override fun setTransactionCategory(bookingId: Long, categoryId: Long?) =
            write("setTransactionCategory($bookingId, ${categoryId ?: "null"})")
        override fun updateTransactionNote(bookingId: Long, note: String) =
            write("updateTransactionNote($bookingId, $note)")
        override fun setTransactionChecked(bookingId: Long, checked: Boolean) =
            write("setTransactionChecked($bookingId, $checked)")
        override fun setBookingTags(bookingId: Long, tagIds: List<Long>) =
            write("setBookingTags($bookingId, ${tagIds.joinToString()})")

        override fun setTransactionSplits(bookingId: Long, splits: List<CoreSplitInput>) =
            write(
                "setTransactionSplits($bookingId, " + splits.joinToString {
                    "${it.amountCents}${it.uuid?.let { uuid -> ":$uuid" } ?: ""}"
                } + ")",
            )

        override fun listTransactionSplits(bookingId: Long): List<CoreSplit> = notWired()
        override fun createTag(name: String, colorHex: String) = write("createTag($name, $colorHex)")
        override fun deleteTag(tagId: Long) = write("deleteTag($tagId)")
        override fun createCategory(name: String, parentId: Long?, sfSymbol: String, colorHex: String) =
            write("createCategory($name, ${parentId ?: "null"}, $sfSymbol, $colorHex)").let { 1L }
        override fun deleteCategory(categoryId: Long) = write("deleteCategory($categoryId)")

        // Bankzugänge (Stufe 3): der Kern führt sie; hier hält der Fake eine kleine Liste.
        var banks: MutableList<uniffi.girocrab_core.BankConnection> = mutableListOf()
        var nextBankId = 1L

        /** Bankleitzahl, die der Schreibpfad mitgegeben hat — leer, wenn er keine kannte. */
        var lastBankCode: String? = null

        override fun addBankConnection(
            connector: String,
            displayName: String,
            loginName: String,
            bankCode: String,
        ): Long {
            lastBankCode = bankCode
            write("addBankConnection($connector, $displayName, $loginName, $bankCode)")
            val id = nextBankId++
            banks.add(coreBank(id, loginName, displayName))
            return id
        }

        override fun addBankConnection(connector: String, displayName: String, loginName: String): Long {
            write("addBankConnection($connector, $displayName, $loginName)")
            val id = nextBankId++
            banks.add(coreBank(id, loginName, displayName))
            return id
        }

        override fun deleteBankConnection(connectionId: Long) {
            write("deleteBankConnection($connectionId)")
            banks.removeAll { it.id == connectionId }
        }
        /** Was der Kern zu einer Rollenauswahl gefragt wurde, in Reihenfolge. */
        val roleQuestions = mutableListOf<String>()

        /** Die Einträge, die dieser Fake als "vom Kern beschriftet" zurückgibt. */
        var roleChoices: List<CategoryRoleChoice> = emptyList()

        override fun categoryRoleChoices(
            role: CategoryRole?,
            inheritedRole: CategoryRole,
            hasParent: Boolean,
        ): List<CategoryRoleChoice> {
            roleQuestions += "${role ?: "null"}, $inheritedRole, $hasParent"
            return roleChoices
        }

        override fun setCategoryRole(categoryId: Long, role: CategoryRole?) =
            write("setCategoryRole($categoryId, ${role ?: "null"})")

        // Stufe 3, Schritt 2: der Abruf. Der Fake spielt die Schritte aus `syncSteps` ab, damit die
        // Zustandsmaschine des ViewModels ohne native Bibliothek prüfbar ist.
        val syncSteps = mutableListOf<SyncStep>()
        var syncCodes = mutableListOf<String>()
        var syncSkipped = false
            private set
        var syncCancelled = false
            private set
        var syncClosed = false
            private set
        var syncFetching = false
        var bankListCalls = 0
            private set

        override fun listBankConnections(): List<uniffi.girocrab_core.BankConnection> {
            bankListCalls++
            return banks.toList()
        }

        override fun beginQuietSync(connectionId: Long, secret: String, demo: Boolean): SyncRun =
            throw UnsupportedOperationException("Stillabgleich läuft hier nicht über den Kern")

        override fun beginAccountSync(accountId: Long, secret: String, demo: Boolean): SyncRun =
            throw UnsupportedOperationException("Konto-Abruf läuft hier nicht über den Kern")

        override fun beginSync(connectionId: Long, secret: String, demo: Boolean): SyncRun {
            write("beginSync($connectionId, $secret, $demo)")
            return object : SyncRun {
                private var index = 0

                private fun next(): SyncStep =
                    syncSteps.getOrElse(index++) { SyncStep.Finished(SyncSummary()) }

                override fun isFetching(): Boolean = syncFetching

                override suspend fun start(): SyncStep = next()

                override suspend fun submitCode(code: String): SyncStep {
                    syncCodes += code
                    return next()
                }

                override suspend fun poll(): SyncStep = next()

                override suspend fun skip(): SyncStep {
                    syncSkipped = true
                    return next()
                }

                override suspend fun cancel() {
                    syncCancelled = true
                }

                override fun close() {
                    syncClosed = true
                }
            }
        }

        // The rules belong to their own test; a fake that silently accepted them would hide wiring.
        override fun saveRule(rule: uniffi.girocrab_core.Rule): Long = notWired()
        override fun deleteRule(ruleId: Long) = notWired()
        override fun applyRules(onlyUncategorized: Boolean): Int = notWired()
        override fun applyRule(ruleId: Long, onlyUncategorized: Boolean): Int = notWired()
        override fun previewRule(rule: uniffi.girocrab_core.Rule, limit: Int): List<uniffi.girocrab_core.Booking> =
            notWired()

        // #2401: der Tresor dieses Tests kennt keine Empfänger; ein Fehler hier würde als
        // Fehlermeldung im Zustand landen und die Schreibprüfungen darunter stören.
        override fun knownRecipients(): List<uniffi.girocrab_core.KnownRecipient> = emptyList()

        private fun notWired(): Nothing = throw UnsupportedOperationException("not part of this test")
    }

    /**
     * Dieselbe Wahl erneut schreibt nichts (#931, ADR 0003): `set_category_role` stempelt `role_ms`,
     * und eine nie gewählte Rolle gilt danach als gewählt — Importe und Updates fassen die
     * Kategorie dann nicht mehr an.
     */
    @Test
    fun choosingTheStoredRoleAgainWritesNothing() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        val stored = Category(id = "7", name = "Wohnen", role = CategoryRole.Investment)
        vm.adoptOwnVault(VaultSnapshot(categories = listOf(stored)), vault)

        vm.setCategoryRole("7", CategoryRole.Investment)
        await(vm)

        assertEquals("gleiche Wahl: kein Schreibzugriff auf den Kern", emptyList<String>(), vault.calls)
        assertEquals("gelesen wird trotzdem", 1, vault.reloads)
    }

    /** Eine andere Wahl geht an den Kern — auch das Zurücksetzen auf „erben" (`null`). */
    @Test
    fun aDifferentRoleReachesTheCore() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        val stored = Category(id = "7", name = "Wohnen", role = CategoryRole.Investment)
        vm.adoptOwnVault(VaultSnapshot(categories = listOf(stored)), vault)

        vm.setCategoryRole("7", null)
        await(vm)

        assertEquals(listOf("setCategoryRole(7, null)"), vault.calls)
    }

    @Test
    fun theRoleChoicesComeFromTheCoreUnchanged() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        val choices = listOf(
            CategoryRoleChoice(role = null, label = "Standard (Konsum)", selected = true),
            CategoryRoleChoice(role = CategoryRole.Income, label = "Einkommen", selected = false),
        )
        vault.roleChoices = choices
        val category = Category(id = "7", name = "Wohnen", inheritedRole = CategoryRole.Consumption)
        vm.adoptOwnVault(VaultSnapshot(categories = listOf(category)), vault)

        assertEquals(choices, vm.categoryRoleChoices(category))
        assertEquals(
            "die Frage geht genau so an den Kern, wie die Auswahl sie braucht",
            listOf("null, Consumption, false"),
            vault.roleQuestions,
        )
    }

    /** Ohne Kern-Handle (Demo) gibt es keine Beschriftung: der Kern liefert sie, nicht Kotlin. */
    @Test
    fun withoutAHandleThereAreNoRoleChoices() {
        val vm = AppViewModel()
        val category = Category(id = "c_1", name = "Wohnen")

        assertNull(vm.categoryRoleChoices(category))
    }

    @Test
    fun aCategoryWriteReachesTheCoreAndTheScreenShowsTheCore() {
        val vm = AppViewModel()
        // The core on the other side of the call stores category 9, not the 3 that was asked for.
        val vault = RecordingVault(answer = { VaultSnapshot(bookings = listOf(booking(categoryId = "9"))) })
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.setCategory("7", "3")
        await(vm)

        assertEquals(listOf("setTransactionCategory(7, 3)"), vault.calls)
        assertEquals("one reload after the write", 1, vault.reloads)
        assertEquals(
            "the reloaded value, not the one the screen would have guessed",
            "9",
            vm.state.value.data.bookings.single().categoryId,
        )
        assertNull(vm.state.value.error)
        assertFalse("nothing is left in flight", vm.state.value.saving)
    }

    @Test
    fun aFailedWriteShowsTheMessageAndKeepsTheStoredData() {
        val vm = AppViewModel()
        val vault = RecordingVault(failOn = "setTransactionCategory")
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.setCategory("7", "3")
        await(vm)

        assertNull(
            "nothing was written, so nothing may be shown either",
            vm.state.value.data.bookings.single().categoryId,
        )
        val error = vm.state.value.error
        assertNotNull("a rejected write must not stay silent", error)
        assertTrue("unexpected message: $error", error!!.contains("Kategorie speichern fehlgeschlagen"))
        assertTrue("the core's reason is part of the message: $error", error.contains("Schreibfehler im Test"))
        assertEquals("no reload after a failed write", 0, vault.reloads)
        assertFalse(vm.state.value.saving)
    }

    /**
     * #1430: die Teile gehen an den Kern (`set_transaction_splits`, vorher nur in den Speicherabzug).
     * Die vorhandene Identität eines Teils muss mit — ohne sie bekäme bei jedem Speichern jeder Teil
     * eine neue, und eine Verknüpfung daran (Erstattung) wäre weg.
     */
    @Test
    fun aSplitWriteReachesTheCoreWithThePartIdentities() {
        val kept = SplitPart(categoryId = "3", amountCents = -4_00, note = "A", uuid = "teil-a")
        val fresh = SplitPart(categoryId = null, amountCents = -8_34, note = "B")
        val vm = AppViewModel()
        val vault = RecordingVault(answer = { VaultSnapshot(bookings = listOf(booking(splits = listOf(kept, fresh)))) })
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.setSplits("7", listOf(kept, fresh))
        await(vm)

        assertEquals(listOf("setTransactionSplits(7, -400:teil-a, -834)"), vault.calls)
        assertEquals("one reload after the write", 1, vault.reloads)
        assertEquals("the core's answer, not the local edit", 2, vm.state.value.data.bookings.single().splits.size)
        assertNull(vm.state.value.error)
    }

    /** Stufe 3, Schritt 1: ein Bankzugang wird im Tresor angelegt, nicht im Zustand der App. */
    @Test
    fun aBankConnectionGoesToTheCoreAndComesBack() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.addBankConnection(ConnectorKind.FinTS, "Testbank", "demo")
        await(vm)

        assertEquals(listOf("addBankConnection(FinTS, Testbank, demo)"), vault.calls)
        assertEquals("die Liste kommt aus dem Kern", 1, vm.state.value.bankConnections.size)
        val row = vm.state.value.bankConnections.single()
        assertEquals("Testbank", row.displayName)
        assertEquals("demo", row.loginName)
        assertEquals(ConnectorKind.FinTS, row.connector)
        assertNull(vm.state.value.error)
    }

    /**
     * iOS startet nach dem Anlegen den ersten Abruf (`AppModel+Connections.swift`,
     * `addConnectionStored` → `requestSync`): die Oberfläche fragt dann frisch nach der PIN.
     * Android durfte den Zugang nicht still stehen lassen — „hinzugefügt, aber nichts passiert".
     */
    @Test
    fun afterAddingABankTheFirstSyncIsAskedFor() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.addBankConnection(ConnectorKind.FinTS, "Testbank", "demo")
        await(vm)

        val askedFor = vm.state.value.syncPinFor
        assertNotNull("nach dem Anlegen wartet die PIN-Abfrage", askedFor)
        assertEquals("Testbank", askedFor!!.displayName)
        assertNull(vm.state.value.error)
    }

    /**
     * Zwei FinTS-Banken mit demselben Login würden im Kern zu einem Zugang verschmelzen
     * (`add_bank_connection` unterscheidet nur am Anmeldenamen). Die App lehnt das sichtbar ab,
     * statt den ersten Zugang still umzubenennen.
     */
    @Test
    fun aSecondBankWithTheSameLoginIsRefused() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(3, "demo", "Alte Bank"))
            nextBankId = 4
        }
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)
        runBlocking { vm.banksLoad?.join() }

        vm.addBankConnection(ConnectorKind.FinTS, "Neue Bank", "demo")
        await(vm)

        assertEquals("nichts geschrieben", emptyList<String>(), vault.calls)
        val error = vm.state.value.error.orEmpty()
        assertTrue("die Meldung nennt den bestehenden Zugang: $error", error.contains("Alte Bank"))
        assertEquals("die Liste bleibt, wie sie war", 1, vm.state.value.bankConnections.size)
    }

    /**
     * #2660-Review: die Prüfung auf gleiche Anmeldenamen lief im Aufrufer gegen `_state`. Zwei
     * Anfragen kurz hintereinander sahen dort beide eine leere Liste und legten den Zugang doppelt
     * an. Jetzt wird im Schreibzugriff gegen den Tresor geprüft.
     */
    @Test
    fun twoAddsInARowCannotBothCreateTheSameLogin() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.addBankConnection(ConnectorKind.FinTS, "Erste Bank", "demo")
        vm.addBankConnection(ConnectorKind.FinTS, "Zweite Bank", "demo")
        await(vm)

        assertEquals(
            "nur der erste Zugang erreicht den Kern",
            listOf("addBankConnection(FinTS, Erste Bank, demo)"),
            vault.calls,
        )
        assertNotNull("die zweite Anfrage wird abgelehnt", vm.state.value.error)
        assertEquals("ein Zugang", 1, vm.state.value.bankConnections.size)
    }

    /**
     * Die Bankleitzahl gehört zum Zugang (#2660 review): der Kern schlüsselt FinTS-Zugänge als
     * `fints:<blz>` und findet darüber die FinTS-URL des Instituts. Ohne sie fielen zwei Banken
     * mit demselben Login zusammen.
     */
    @Test
    fun theBankCodeReachesTheCore() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.addBankConnection(ConnectorKind.FinTS, "DKB", "demo", bankCode = "12030000")
        await(vm)

        assertEquals(
            listOf("addBankConnection(FinTS, DKB, demo, 12030000)"),
            vault.calls,
        )
        assertEquals("12030000", vault.lastBankCode)
    }

    /** Ein leerer Anmeldename ist ein Eingabefehler und erreicht den Kern nicht. */
    @Test
    fun aBlankLoginNeverReachesTheCore() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.addBankConnection(ConnectorKind.FinTS, "Testbank", "   ")
        await(vm)

        assertEquals("kein Schreibzugriff", emptyList<String>(), vault.calls)
        assertNotNull("aber eine Meldung", vm.state.value.error)
    }

    /** Löschen geht über den Kern; die Liste danach ist die des Tresors. */
    @Test
    fun deletingABankConnectionReloadsTheListFromTheCore() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(7, "demo", "Testbank"))
            nextBankId = 8
        }
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)
        runBlocking { vm.banksLoad?.join() }
        assertEquals("gelesen beim Öffnen", 1, vm.state.value.bankConnections.size)

        vm.deleteBankConnection(7)
        await(vm)

        assertEquals(listOf("deleteBankConnection(7)"), vault.calls)
        assertEquals("die Liste ist leer", 0, vm.state.value.bankConnections.size)
    }


    /** A demo id must not be coerced into a number: it would write to a different row. */
    @Test
    fun aDemoIdFailsLoudlyInsteadOfWritingSomewhereElse() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking(id = "b_tr_1"))), vault)

        vm.setCategory("b_tr_1", "3")
        await(vm)

        val error = vm.state.value.error
        assertNotNull(error)
        assertTrue("unexpected message: $error", error!!.contains("keine Kern-Id"))
        assertTrue("nothing reached the core", vault.calls.isEmpty())
    }

    /** Without a handle (the demo snapshot) the local edit stays the only truth, as before. */
    @Test
    fun withoutAHandleTheEditStaysLocal() {
        val vm = AppViewModel()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault = null)

        vm.setCategory("7", "3")
        await(vm)

        assertEquals("3", vm.state.value.data.bookings.single().categoryId)
        assertNull(vm.state.value.error)
        assertFalse(vm.state.value.saving)
    }

    /**
     * The sheet saves the note when the field is left (`NoteField`), so the write goes straight
     * through — no delay, nothing to lose on a lock.
     */
    @Test
    fun aNoteGoesStraightThrough() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.setNote("7", "Notiz")
        await(vm)

        assertEquals(listOf("updateTransactionNote(7, Notiz)"), vault.calls)
        assertEquals(1, vault.reloads)
    }

    /**
     * Two quick taps: the second write must see what the first one stored, otherwise it repeats the
     * first value instead of toggling back (review on this PR).
     */
    @Test
    fun twoQuickTapsToggleBackInsteadOfWritingTheSameValueTwice() {
        var stored = true
        val vm = AppViewModel()
        val vault = RecordingVault(answer = { call ->
            if (call.startsWith("setTransactionChecked")) {
                stored = call.substringAfter(", ").removeSuffix(")").toBoolean()
            }
            VaultSnapshot(bookings = listOf(booking(checked = stored)))
        })
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking(checked = true))), vault)

        vm.toggleBookingChecked("7")
        vm.toggleBookingChecked("7")
        await(vm)

        assertEquals(listOf("setTransactionChecked(7, false)", "setTransactionChecked(7, true)"), vault.calls)
        assertTrue("the screen ends on the second tap", vm.state.value.data.bookings.single().checked)
    }

    /** Same for tags: `set_booking_tags` replaces the whole set, so the second tap must include the first. */
    @Test
    fun twoQuickTagTapsKeepBothTags() {
        var stored: Set<String> = emptySet()
        val vm = AppViewModel()
        val vault = RecordingVault(answer = { call ->
            if (call.startsWith("setBookingTags")) {
                stored = call.removePrefix("setBookingTags(7, ").removeSuffix(")")
                    .split(",").map { it.trim() }.filter { it.isNotEmpty() }.toSet()
            }
            VaultSnapshot(bookings = listOf(booking().copy(tagIds = stored)))
        })
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.toggleTag("7", "1")
        vm.toggleTag("7", "2")
        await(vm)

        assertEquals(listOf("setBookingTags(7, 1)", "setBookingTags(7, 1, 2)"), vault.calls)
    }

    @Test
    fun writesKeepTheOrderTheyWereMadeIn() {
        val vm = AppViewModel()
        val vault = RecordingVault()
        vm.adoptOwnVault(VaultSnapshot(bookings = listOf(booking())), vault)

        vm.setCategory("7", "3")
        vm.addTag("Spende", 0xFF00FF00)

        await(vm)
        assertEquals(
            listOf("setTransactionCategory(7, 3)", "createTag(Spende, #00FF00)"),
            vault.calls,
        )
    }

    @Test
    fun exportSurvivesRecreationBeforeTheResultAndDuringTheWrite() {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val destination = File.createTempFile("test-export-", ".girocrab-backup", app.cacheDir)
        val writeStarted = CountDownLatch(1)
        val allowFinish = CountDownLatch(1)
        val vault = RecordingVault(beforeWriteBackup = {
            writeStarted.countDown()
            check(allowFinish.await(15, TimeUnit.SECONDS)) { "Export was not released" }
        })
        val intent = Intent(app, MainActivity::class.java).putExtra("skip_intro", true)
        try {
            ActivityScenario.launch<MainActivity>(intent).use { scenario ->
                try {
                    lateinit var vm: AppViewModel
                    lateinit var job: Job
                    scenario.onActivity { activity ->
                        vm = ViewModelProvider(activity)[AppViewModel::class.java]
                        vm.adoptOwnVault(VaultSnapshot(), vault)
                        assertTrue(vm.prepareBackupExport("geheim1234"))
                    }

                    scenario.recreate()
                    scenario.onActivity { activity ->
                        assertSame(vm, ViewModelProvider(activity)[AppViewModel::class.java])
                        job = checkNotNull(vm.finishBackupExport(Uri.fromFile(destination), app))
                    }
                    assertTrue("the first writer entered the core", writeStarted.await(5, TimeUnit.SECONDS))

                    scenario.recreate()
                    scenario.onActivity { activity ->
                        val retained = ViewModelProvider(activity)[AppViewModel::class.java]
                        assertSame(vm, retained)
                        assertTrue(retained.backup.value.busy)
                        assertFalse(retained.prepareBackupExport("anderes1234"))
                        assertFalse(retained.prepareBackupRestore())
                        assertTrue(retained.backup.value.problem.orEmpty().contains("bereits"))
                    }

                    allowFinish.countDown()
                    runBlocking { job.join() }
                    assertFalse(vm.backup.value.busy)
                    assertTrue(vm.backup.value.problem.orEmpty().contains("bereits"))
                    assertEquals("geheim1234", vault.backupPassword)
                    assertEquals("Test-Sicherung", destination.readText())
                    assertFalse(File(checkNotNull(vault.backupPath)).exists())
                } finally {
                    allowFinish.countDown()
                }
            }
        } finally {
            destination.delete()
        }
    }

    @Test
    fun aFailedBackupReportsTheCoresReason() = runBlocking {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val destination = File.createTempFile("test-export-", ".girocrab-backup", app.cacheDir)
        val vm = AppViewModel()
        val vault = RecordingVault(failOn = "writeBackup")
        try {
            withContext(Dispatchers.Main) {
                vm.adoptOwnVault(VaultSnapshot(), vault)
                assertTrue(vm.prepareBackupExport("geheim1234"))
                checkNotNull(vm.finishBackupExport(Uri.fromFile(destination), app))
            }.join()

            assertFalse(vm.backup.value.busy)
            assertTrue(vm.backup.value.problem.orEmpty().contains("Schreibfehler im Test"))
            assertEquals(0L, destination.length())
        } finally {
            destination.delete()
        }
    }

    @Test
    fun cancellingTheDestinationPickerLetsASecondExportStart() = runBlocking(Dispatchers.Main) {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val vm = AppViewModel()
        assertTrue(vm.prepareBackupExport("geheim1234"))
        assertNull(vm.finishBackupExport(null, app))
        assertFalse(vm.backup.value.busy)
        assertTrue(vm.prepareBackupExport("anderes1234"))
        assertNull(vm.finishBackupExport(null, app))
    }

    @Test
    fun aRestoreHandsThePasswordToTheCoreAndLocksTheVault() = runBlocking {
        val vault = RecordingVault()
        val vm = AppViewModel()
        withContext(Dispatchers.Main) { vm.adoptOwnVault(VaultSnapshot(), vault) }
        stageAndRestore(vm)
        assertNull(vm.backup.value.problem)
        assertEquals("geheim1234", vault.restorePassword)
        assertFalse(File(checkNotNull(vault.restorePath)).exists())
        assertEquals(VaultState.Locked, vm.state.value.vaultState)
    }

    @Test
    fun restoringNeedsAnOpenVaultAndSaysSo() = runBlocking {
        val vm = AppViewModel()
        stageAndRestore(vm)
        assertTrue(vm.backup.value.problem.orEmpty().contains("Kein Tresor geöffnet"))
    }

    private suspend fun stageAndRestore(vm: AppViewModel) {
        val app = InstrumentationRegistry.getInstrumentation().targetContext
        val source = File.createTempFile("test-restore-", ".girocrab-backup", app.cacheDir)
        try {
            source.writeText("Test-Sicherung")
            withContext(Dispatchers.Main) {
                assertTrue(vm.prepareBackupRestore())
                checkNotNull(vm.stageBackupRestore(Uri.fromFile(source), app))
            }.join()
            assertTrue(vm.backup.value.busy)
            assertEquals(source.name, vm.backup.value.restoreFileName)
            withContext(Dispatchers.Main) {
                checkNotNull(vm.restoreBackup("geheim1234"))
            }.join()
            assertFalse(vm.backup.value.busy)
        } finally {
            source.delete()
        }
    }

    private fun booking(
        id: String = "7",
        categoryId: String? = null,
        checked: Boolean = true,
        splits: List<SplitPart> = emptyList(),
    ) = Booking(
        id = id,
        accountId = "1",
        bookingDate = LocalDate.parse("2026-11-02"),
        amountCents = -12_34,
        counterparty = "Kiosk",
        purpose = "",
        categoryId = categoryId,
        checked = checked,
        splits = splits,
    )

    /**
     * Waits for the queued write instead of sleeping a fixed time. The ViewModel runs its writes on
     * `Dispatchers.Main`, so polling from the instrumentation thread keeps that looper free.
     */
    private fun await(vm: AppViewModel, timeoutMs: Long = 5_000) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (vm.lastWrite?.isCompleted != false) return
            Thread.sleep(10)
        }
        throw AssertionError("the write did not finish within $timeoutMs ms")
    }

    // ------------------------------------------------------------------------------------------
    // Stufe 3, Schritt 2: der Bankabruf. Der Kern führt die Zustandsmaschine (`begin_sync` →
    // `start` → `submit_code`/`poll`/`skip`); hier wird geprüft, dass die App sie fährt, auf den
    // Nutzer nur dort wartet, wo sie muss, und als Meldung die Zahlen des Kerns zeigt.
    // ------------------------------------------------------------------------------------------

    /** Ein Code der Bank wird abgefragt, weitergegeben und die Zahlen des Kerns sind die Meldung. */
    @Test
    fun aCodeChallengeIsAnsweredAndTheFetchedNumbersAreTheNotice() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(5, "demo", "Testbank"))
            syncSteps += SyncStep.NeedsChallenge(syncChallenge(ChallengeKind.CODE))
            syncSteps += SyncStep.Finished(SyncSummary(accountsUpdated = 2, transactionsImported = 12))
        }
        vm.adoptOwnVault(VaultSnapshot(), vault)
        runBlocking { vm.banksLoad?.join() }

        val connection = vm.state.value.bankConnections.single()
        vm.requestSync(connection)
        assertEquals("die PIN-Abfrage gehört zum Zugang", connection.id, vm.state.value.syncPinFor?.id)

        vm.startSync(connection.id, "12345")
        runBlocking { vm.lastSync?.join() }

        assertEquals("die Bank fragt nach dem Code", ChallengeKind.CODE, vm.state.value.syncChallenge?.kind)
        assertFalse("auf den Nutzer wartet die App, sie arbeitet nicht", vm.state.value.syncBusy)
        assertNull("ohne Code noch keine Meldung", vm.state.value.syncNotice)

        vm.submitSyncCode("654321")
        runBlocking { vm.lastSync?.join() }

        assertEquals(listOf("654321"), vault.syncCodes)
        assertNull("die Frage ist beantwortet", vm.state.value.syncChallenge)
        assertEquals(
            "die Meldung sind die Zahlen des Kerns, keine eigene Zählung",
            "2 Konten aktualisiert, 12 neue Buchungen",
            vm.state.value.syncNotice,
        )
        assertTrue("der Lauf ist geschlossen", vault.syncClosed)
        assertTrue("Bankliste nach dem Abruf neu gelesen", vault.bankListCalls >= 2)
        assertNull(vm.state.value.error)
    }

    /** Eine Freigabe in der Bank-App fragt niemanden: die App fragt selbst weiter, bis der Kern fertig ist. */
    @Test
    fun aPushApprovalIsPolledWithoutAskingTheUser() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(6, "demo", "Testbank"))
            syncSteps += SyncStep.NeedsChallenge(syncChallenge(ChallengeKind.PUSH))
            syncSteps += SyncStep.StillWaiting(syncChallenge(ChallengeKind.PUSH))
            syncSteps += SyncStep.Finished(SyncSummary(transactionsImported = 3))
        }
        vm.adoptOwnVault(VaultSnapshot(), vault)
        runBlocking { vm.banksLoad?.join() }

        vm.startSync(6, "")
        runBlocking { vm.lastSync?.join() }

        assertEquals("nur die Zahlen des Kerns", "3 neue Buchungen", vm.state.value.syncNotice)
        assertTrue("ohne Eingabe des Nutzers", vault.syncCodes.isEmpty())
        assertNull("keine offene Frage mehr", vm.state.value.syncChallenge)
        assertFalse(vm.state.value.syncBusy)
    }

    /** Abbruch sagt, was gespeichert ist, und schließt den Lauf — statt ihn stehen zu lassen. */
    @Test
    fun cancellingReportsWhatIsStoredAndClosesTheRun() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(7, "demo", "Testbank"))
            syncSteps += SyncStep.NeedsChallenge(syncChallenge(ChallengeKind.CODE))
        }
        vm.adoptOwnVault(VaultSnapshot(), vault)
        runBlocking { vm.banksLoad?.join() }

        vm.startSync(7, "")
        runBlocking { vm.lastSync?.join() }
        assertNotNull("der Lauf wartet auf einen Code", vm.state.value.syncChallenge)

        vm.cancelSync()
        runBlocking { vm.lastSync?.join() }

        assertTrue("der Kern hat den Abbruch bekommen", vault.syncCancelled)
        assertTrue("der Handle ist zu", vault.syncClosed)
        val notice = vm.state.value.syncNotice.orEmpty()
        assertTrue("die Meldung sagt, was gespeichert ist: $notice", notice.contains("Abruf abgebrochen"))
        assertNull(vm.state.value.syncChallenge)
    }

    /** Solange ein Lauf offen ist, startet kein zweiter — sonst wäre der erste unerreichbar. */
    @Test
    fun aSecondFetchIsRefusedWhileOneIsOpen() {
        val vm = AppViewModel()
        val vault = RecordingVault().apply {
            banks.add(coreBank(8, "demo", "Testbank"))
            syncSteps += SyncStep.NeedsChallenge(syncChallenge(ChallengeKind.CODE))
        }
        vm.adoptOwnVault(VaultSnapshot(), vault)
        runBlocking { vm.banksLoad?.join() }

        vm.startSync(8, "")
        runBlocking { vm.lastSync?.join() }
        vm.startSync(8, "")
        runBlocking { vm.lastSync?.join() }

        assertEquals(
            "nur der erste Aufruf ging an den Kern",
            1,
            vault.calls.count { it.startsWith("beginSync") },
        )
        val error = vm.state.value.error.orEmpty()
        assertTrue("die Meldung sagt, warum: $error", error.contains("bereits ein Abruf"))
    }
}
