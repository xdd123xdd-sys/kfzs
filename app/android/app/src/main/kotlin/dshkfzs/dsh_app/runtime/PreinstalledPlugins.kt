package dshkfzs.dsh_app.runtime

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.File
import java.io.InputStream
import java.util.zip.ZipInputStream

/**
 * The knowledge plugin bundled with a fresh install: seeded into a new `web`
 * profile before 空分助手 creates it, so reinstalling the app keeps the plugin
 * in the persistent user layer instead of the replaceable rootfs.
 */
object PreinstalledPlugins {
    const val KNOWLEDGE_PACKAGE = "@lemoncat7/dsh-knowledge"
    private const val KNOWLEDGE_VERSION = "2.24.2"
    private const val PPT_PACKAGE = "dsh-ppt"
    private const val PPT_VERSION = "1.3.2"
    private const val WEEKLY_PACKAGE = "dsh-weekly-goal"
    private const val WEEKLY_VERSION = "0.8.10"
    private const val NOTES_PACKAGE = "@suiji-ai/dsh-agentic-notes"
    private const val NOTES_VERSION = "0.5.1"
    private val BUNDLED_PLUGINS = listOf(
        Triple(KNOWLEDGE_PACKAGE, KNOWLEDGE_VERSION, "preinstall/dsh-knowledge.zip"),
        Triple(PPT_PACKAGE, PPT_VERSION, "preinstall/dsh-ppt.zip"),
        Triple(WEEKLY_PACKAGE, WEEKLY_VERSION, "preinstall/dsh-weekly-goal.zip"),
        Triple(NOTES_PACKAGE, NOTES_VERSION, "preinstall/dsh-agentic-notes.zip"),
    )
    private const val PROFILE_PATCH = """# Your patch layer for this dsh profile, applied after every bundle layer:
# a top-level YAML array of loader patch entries (id-targeted config
# overrides, disables, and insert lists; `!!js` expressions allowed).
[]
"""
    private const val PROFILE_PNPM_WORKSPACE = """packages:
  - .

nodeLinker: hoisted
autoInstallPeers: false
"""
    private val CORE_BUNDLES = listOf(
        "@deepseek-ai/dsh-base",
        "@deepseek-ai/dsh-web-app",
        "@deepseek-ai/dsh-client-ui-exec-host",
    )

    /**
     * Seeds the knowledge plugin only when the `web` profile does not exist yet.
     * Existing profiles (including one where the person removed the plugin) are untouched.
     * @return true when this call created the profile.
     */
    fun seedFirstInstall(context: Context, rootfs: File): Boolean =
        seedProfile(LastKnownGood.webDir(rootfs)) { asset -> context.assets.open(asset) }

    internal fun seedProfile(profileDir: File, asset: (String) -> InputStream): Boolean {
        val manifest = File(profileDir, "package.json")
        if (manifest.exists()) return false
        try {
            profileDir.mkdirs()
            for ((_, _, assetPath) in BUNDLED_PLUGINS) {
                asset(assetPath).use { extract(it, profileDir) }
            }
            // DSH's own initProfile() is skipped when package.json already exists.
            SafeMode.writeAtomic(File(profileDir, "cordis.patch.yml"), PROFILE_PATCH)
            SafeMode.writeAtomic(File(profileDir, "pnpm-workspace.yaml"), PROFILE_PNPM_WORKSPACE)
            SafeMode.writeAtomic(manifest, manifestJson() + "\n")
            return true
        } catch (error: Throwable) {
            manifest.delete()
            File(profileDir, "node_modules").deleteRecursively()
            throw error
        }
    }

    private fun manifestJson(): String {
        val dependencies = JSONObject()
        val bundles = JSONArray()
        CORE_BUNDLES.forEach { bundles.put(it) }
        for ((name, version, _) in BUNDLED_PLUGINS) {
            dependencies.put(name, version)
            bundles.put(name)
        }
        return JSONObject()
            .put("name", "dsh-profile-web")
            .put("private", true)
            .put("dependencies", dependencies)
            .put("dsh", JSONObject().put("profile", JSONObject().put("bundles", bundles)))
            .toString(2)
            .replace("\\/", "/")
    }

    private fun extract(raw: InputStream, target: File) {
        val root = target.canonicalFile
        ZipInputStream(BufferedInputStream(raw)).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val out = File(root, entry.name).canonicalFile
                require(out.path == root.path || out.path.startsWith(root.path + File.separator)) {
                    "preinstall entry escapes profile: ${entry.name}"
                }
                if (entry.isDirectory) {
                    out.mkdirs()
                } else {
                    out.parentFile?.mkdirs()
                    out.outputStream().use { zip.copyTo(it) }
                }
                zip.closeEntry()
            }
        }
    }
}
