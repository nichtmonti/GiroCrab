package de.girocrab.app.security

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import de.girocrab.app.model.CategoryRole
import java.io.File
import java.security.SecureRandom
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Die Rollenauswahl einer Kategorie (#931) gegen den echten Kern: die freie Kernfunktion
 * `category_role_choices` (im Client über die generierte Bindung) und `Vault::set_category_role`
 * über den Namen, den `callWith` auflöst.
 *
 * Eine Reflection-Lücke — falscher Name oder falsche Argumentzahl — löst hier eine
 * `IllegalStateException` aus, während der Kern zu einer unbekannten Kategorie seine eigene
 * `NotFound`-Meldung liefert. Nur die echte Bindung beweist, dass beides stimmt.
 */
@RunWith(AndroidJUnit4::class)
class NativeVaultCategoryRoleTest {

    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private val dir = File(context.filesDir, "test-native-roles")
    private val opener = NativeVaultOpener()
    private val path get() = File(dir, "roles.sqlcipher").path

    /** Derselbe Schlüssel beim zweiten Öffnen — der Tresor ist damit verschlüsselt. */
    private lateinit var key: ByteArray

    @Before
    fun clean() {
        dir.deleteRecursively()
        dir.mkdirs()
        key = ByteArray(NativeVaultOpener.MASTER_KEY_BYTES).also { SecureRandom().nextBytes(it) }
    }

    @After
    fun tearDown() {
        dir.deleteRecursively()
    }

    @Test
    fun theChoicesComeFromTheCoreAndAChoiceSurvivesReopening() {
        val picked = open { vault ->
            vault.seedDemoData()
            val category = noRoleCategory(vault)
            val choices = vault.categoryRoleChoices(
                category.role,
                category.inheritedRole,
                category.parentId != null,
            )

            assertEquals("erben zuerst, dann die sechs Rollen", 7, choices.size)
            assertNull("der erste Eintrag ist „erben“", choices.first().role)
            assertEquals("genau eine Wahl ist die aktuelle", 1, choices.count { it.selected })
            assertTrue("der Kern beschriftet selbst", choices.all { it.label.isNotBlank() })
            assertTrue(
                "die sechs Rollen tragen ihren Namen ohne Zusatz",
                choices.filter { it.role != null }.none { it.label.contains("(") },
            )

            val id = coreId(category.id)
            vault.setCategoryRole(id, CategoryRole.Investment)
            val after = vault.snapshot().categories.first { it.id == category.id }
            assertEquals("die Wahl steht im Tresor", CategoryRole.Investment, after.role)
            id
        }

        open { vault ->
            val reopened = vault.snapshot().categories.first { it.id == picked.toString() }
            assertEquals("die Wahl überlebt das Schließen", CategoryRole.Investment, reopened.role)
        }
    }

    /** Zurücksetzen heißt „erben": `null` im Kern, und der Picker zeigt es als getroffene Wahl. */
    @Test
    fun resettingToInheritIsAChoiceToo() {
        val checked = open { vault ->
            vault.seedDemoData()
            val category = noRoleCategory(vault)
            val id = coreId(category.id)
            vault.setCategoryRole(id, CategoryRole.Loan)
            vault.setCategoryRole(id, null)
            val after = vault.snapshot().categories.first { it.id == category.id }
            assertNull("ausdrückliches Erben", after.role)

            val choices = vault.categoryRoleChoices(after.role, after.inheritedRole, after.parentId != null)
            assertTrue("„erben“ ist die aktuelle Wahl", choices.first().selected)
            id
        }

        open { vault ->
            val category = vault.snapshot().categories.first { it.id == checked.toString() }
            assertNull("auch nach dem Neustart erbt sie", category.role)
        }
    }

    /**
     * Eine Kategorie ohne eigene Rolle: die Demo-Saat setzt Rollen nur für ihre eingebauten
     * Kategorien, alles andere erbt.
     */
    private fun noRoleCategory(vault: OwnVault) = vault.snapshot().categories.firstOrNull { it.role == null }
        ?: throw AssertionError("die Demo-Saat liefert keine Kategorie ohne Rolle")

    /** App-Ids sind Strings, der Kern nimmt `i64` — hier laut scheitern statt still ins Leere. */
    private fun coreId(id: String): Long =
        id.toLongOrNull() ?: throw AssertionError("„$id“ ist keine Kern-Id")

    private fun <T> open(block: (OwnVault) -> T): T {
        val vault = opener.open(path, key)
            ?: throw AssertionError("opener returned no handle (core not linked?)")
        return vault.use(block)
    }
}
