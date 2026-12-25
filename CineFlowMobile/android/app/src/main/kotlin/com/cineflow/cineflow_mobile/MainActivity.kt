package com.cineflow.cineflow_mobile

import android.app.PictureInPictureParams
import android.content.ContentValues
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import android.util.Rational
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val channelName = "cineflow/media"
    private val executor = Executors.newFixedThreadPool(2)
    private val metaExecutor = Executors.newFixedThreadPool(4)
    private val seekExecutor = Executors.newSingleThreadExecutor()
    private val storyboardExecutor = Executors.newSingleThreadExecutor()
    private val seekLock = Any()
    private var seekRetriever: MediaMetadataRetriever? = null
    private var seekRetrieverPath: String = ""
    @Volatile
    private var latestSeekSeq: Long = 0L
    @Volatile
    private var storyboardToken: Long = 0L
    @Volatile
    private var lastLiveSeekAtMs: Long = 0L
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaChannel: MethodChannel? = null
    private val seekReleaseRunnable = Runnable { releaseSeekRetriever() }

    private fun releaseSeekRetriever() {
        synchronized(seekLock) {
            try {
                seekRetriever?.release()
            } catch (_: Throwable) {
            }
            seekRetriever = null
            seekRetrieverPath = ""
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        mediaChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        mediaChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getVideoMeta" -> {
                    val path = call.argument<String>("path") ?: ""
                    val cacheDir = call.argument<String>("cacheDir") ?: cacheDir.absolutePath
                    metaExecutor.execute {
                        val data = extractMetaAndThumb(path, cacheDir)
                        mainHandler.post { result.success(data) }
                    }
                }
                "getInitialUri" -> {
                    val uri = if (intent?.action == Intent.ACTION_VIEW) intent?.dataString else null
                    result.success(uri)
                }
                "enterPip" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        try {
                            val params = PictureInPictureParams.Builder()
                                .setAspectRatio(Rational(16, 9))
                                .build()
                            val ok = enterPictureInPictureMode(params)
                            result.success(ok)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "saveScreenshot" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val filename = call.argument<String>("filename") ?: "CineFlow_Snap.jpg"
                    if (bytes == null) {
                        result.success(false)
                    } else {
                        executor.execute {
                            val saved = saveImageToGallery(bytes, filename)
                            mainHandler.post { result.success(saved) }
                        }
                    }
                }
                "installApk" -> {
                    val path = call.argument<String>("path") ?: ""
                    result.success(launchApkInstaller(path))
                }
                "getSeekFrame" -> {
                    val path = call.argument<String>("path") ?: ""
                    val posMs = (call.argument<Number>("posMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                    lastLiveSeekAtMs = System.currentTimeMillis()
                    val seq = ++latestSeekSeq
                    seekExecutor.execute {
                        if (seq != latestSeekSeq) {
                            mainHandler.post { result.success(null) }
                            return@execute
                        }
                        val bytes = extractSeekFrameBytes(path, posMs)
                        mainHandler.post { result.success(bytes) }
                    }
                }
                "getCachedStoryboard" -> {
                    val path = call.argument<String>("path") ?: ""
                    executor.execute {
                        val map = loadCachedStoryboard(path)
                        mainHandler.post { result.success(map) }
                    }
                }
                "startSeekStoryboard" -> {
                    val path = call.argument<String>("path") ?: ""
                    val durationMs = (call.argument<Number>("durationMs")?.toLong() ?: 0L).coerceAtLeast(0L)
                    startStoryboardWarmup(path, durationMs)
                    result.success(true)
                }
                "stopSeekStoryboard" -> {
                    ++storyboardToken
                    result.success(true)
                }
                "moveAndHideMedia" -> {
                    val origPath = call.argument<String>("origPath") ?: ""
                    val vaultPath = call.argument<String>("vaultPath") ?: ""
                    executor.execute {
                        val ok = moveAndHideMediaFile(origPath, vaultPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "restoreHiddenMedia" -> {
                    val vaultPath = call.argument<String>("vaultPath") ?: ""
                    val origPath = call.argument<String>("origPath") ?: ""
                    executor.execute {
                        val ok = restoreHiddenMediaFile(vaultPath, origPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "deleteMediaPermanently" -> {
                    val path = call.argument<String>("path") ?: ""
                    executor.execute {
                        val ok = deleteMediaFilePermanently(path)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "moveMediaToFolder" -> {
                    val srcPath = call.argument<String>("srcPath") ?: ""
                    val dstPath = call.argument<String>("dstPath") ?: ""
                    executor.execute {
                        val ok = moveMediaFileToFolder(srcPath, dstPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "createFolderOnDisk" -> {
                    val folderPath = call.argument<String>("folderPath") ?: ""
                    executor.execute {
                        val ok = createFolderDir(folderPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "deleteFolderPermanently" -> {
                    val folderPath = call.argument<String>("folderPath") ?: ""
                    executor.execute {
                        val ok = deleteFolderRecursively(folderPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "renameFolderOnDisk" -> {
                    val srcPath = call.argument<String>("srcPath") ?: ""
                    val dstPath = call.argument<String>("dstPath") ?: ""
                    executor.execute {
                        val ok = renameFolderDir(srcPath, dstPath)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "listInstalledApps" -> {
                    executor.execute {
                        val list = ArrayList<Map<String, Any>>()
                        try {
                            val pm = packageManager
                            val pkgs = pm.getInstalledApplications(0)
                            for (ai in pkgs) {
                                if ((ai.flags and android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0) continue
                                val apk = File(ai.sourceDir)
                                if (!apk.exists()) continue
                                var iconBytes: ByteArray = ByteArray(0)
                                try {
                                    val dr = pm.getApplicationIcon(ai)
                                    val bmp = Bitmap.createBitmap(72, 72, Bitmap.Config.ARGB_8888)
                                    val canvas = android.graphics.Canvas(bmp)
                                    dr.setBounds(0, 0, canvas.width, canvas.height)
                                    dr.draw(canvas)
                                    val baos = ByteArrayOutputStream()
                                    bmp.compress(Bitmap.CompressFormat.PNG, 85, baos)
                                    iconBytes = baos.toByteArray()
                                    bmp.recycle()
                                } catch (_: Throwable) {
                                }
                                list.add(
                                    mapOf(
                                        "name" to pm.getApplicationLabel(ai).toString(),
                                        "packageName" to ai.packageName,
                                        "apkPath" to ai.sourceDir,
                                        "sizeBytes" to apk.length(),
                                        "icon" to iconBytes
                                    )
                                )
                            }
                        } catch (_: Throwable) {
                        }
                        mainHandler.post { result.success(list) }
                    }
                }
                "getStorageInfo" -> {
                    try {
                        val stat = android.os.StatFs(Environment.getExternalStorageDirectory().path)
                        result.success(
                            mapOf(
                                "freeBytes" to stat.availableBytes,
                                "totalBytes" to stat.totalBytes
                            )
                        )
                    } catch (_: Throwable) {
                        result.success(mapOf("freeBytes" to 0L, "totalBytes" to 0L))
                    }
                }
                "scanMediaFile" -> {
                    val path = call.argument<String>("path") ?: ""
                    if (path.isNotEmpty()) {
                        try {
                            MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
                        } catch (_: Throwable) {
                        }
                    }
                    result.success(true)
                }
                "openWifiSettings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_WIFI_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                "openHotspotSettings" -> {
                    try {
                        val intent = Intent("android.settings.TETHER_SETTINGS").apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        startActivity(intent)
                        result.success(true)
                    } catch (_: Throwable) {
                        try {
                            startActivity(Intent(Settings.ACTION_WIRELESS_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                            result.success(true)
                        } catch (_: Throwable) {
                            result.success(false)
                        }
                    }
                }
                "getNetworkState" -> {
                    var wifiOn = false
                    var hotspotOn = false
                    try {
                        val wm = applicationContext.getSystemService(android.content.Context.WIFI_SERVICE) as android.net.wifi.WifiManager
                        wifiOn = wm.isWifiEnabled
                        try {
                            val m = wm.javaClass.getDeclaredMethod("isWifiApEnabled")
                            m.isAccessible = true
                            hotspotOn = (m.invoke(wm) as? Boolean) == true
                        } catch (_: Throwable) {
                            hotspotOn = false
                        }
                    } catch (_: Throwable) {
                    }
                    result.success(mapOf("wifiOn" to wifiOn, "hotspotOn" to hotspotOn))
                }
                "getOwnAppPackages" -> {
                    try {
                        val pm = packageManager
                        val ai = pm.getApplicationInfo(packageName, 0)
                        val pi = pm.getPackageInfo(packageName, 0)
                        val paths = ArrayList<String>()
                        val base = File(ai.sourceDir)
                        if (base.exists()) paths.add(base.absolutePath)
                        var total = if (base.exists()) base.length() else 0L
                        val splits = ai.splitSourceDirs
                        if (splits != null) {
                            for (sp in splits) {
                                val sf = File(sp)
                                if (sf.exists()) {
                                    paths.add(sf.absolutePath)
                                    total += sf.length()
                                }
                            }
                        }
                        result.success(
                            mapOf(
                                "name" to pm.getApplicationLabel(ai).toString(),
                                "packageName" to packageName,
                                "versionName" to (pi.versionName ?: "1.0"),
                                "apkPaths" to paths,
                                "isSplit" to (splits != null && splits.isNotEmpty()),
                                "totalBytes" to total
                            )
                        )
                    } catch (e: Throwable) {
                        result.error("APK_ERR", e.message, null)
                    }
                }
                "getAppApkPaths" -> {
                    val pkg = call.argument<String>("packageName") ?: ""
                    if (pkg.isEmpty()) {
                        result.success(emptyList<String>())
                    } else {
                        try {
                            val ai = packageManager.getApplicationInfo(pkg, 0)
                            val paths = ArrayList<String>()
                            if (File(ai.sourceDir).exists()) paths.add(ai.sourceDir)
                            ai.splitSourceDirs?.forEach { sp ->
                                if (File(sp).exists()) paths.add(sp)
                            }
                            result.success(paths)
                        } catch (_: Throwable) {
                            result.success(emptyList<String>())
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onPictureInPictureModeChanged(isInPictureInPictureMode: Boolean, newConfig: Configuration) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        mediaChannel?.invokeMethod("onPipChanged", isInPictureInPictureMode)
    }

    private fun saveImageToGallery(bytes: ByteArray, filename: String): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply {
                    put(MediaStore.Images.Media.DISPLAY_NAME, filename)
                    put(MediaStore.Images.Media.MIME_TYPE, "image/jpeg")
                    put(MediaStore.Images.Media.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/CineFlow")
                    put(MediaStore.Images.Media.IS_PENDING, 1)
                }
                val uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values) ?: return false
                contentResolver.openOutputStream(uri)?.use { it.write(bytes) } ?: return false
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
                true
            } else {
                val dir = File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), "CineFlow")
                if (!dir.exists()) dir.mkdirs()
                FileOutputStream(File(dir, filename)).use { it.write(bytes) }
                true
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun extractMetaAndThumb(path: String, cacheDirPath: String): Map<String, Any> {
        val out = HashMap<String, Any>()
        out["width"] = 0
        out["height"] = 0
        out["durationMs"] = 0L
        out["thumbPath"] = ""

        val retriever = MediaMetadataRetriever()
        try {
            setDataSourceSafe(retriever, path)
            val w = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val h = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val dur = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            out["width"] = w
            out["height"] = h
            out["durationMs"] = dur

            val dir = File(cacheDirPath, "thumbs")
            if (!dir.exists()) dir.mkdirs()
            val hash = MessageDigest.getInstance("MD5").digest(path.toByteArray())
                .joinToString("") { "%02x".format(it) }.take(16)
            val legacyFile = File(dir, "$hash.jpg")
            if (legacyFile.exists()) {
                try {
                    legacyFile.delete()
                } catch (_: Throwable) {
                }
            }
            val thumbFile = File(dir, "${hash}_v2.jpg")
            if (thumbFile.exists() && thumbFile.length() > 300) {
                out["thumbPath"] = thumbFile.absolutePath
                return out
            }

            val seekUs = if (dur > 20_000L) (dur * 100L).coerceIn(5_000_000L, 45_000_000L) else (dur * 300L)
            val bmp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                retriever.getScaledFrameAtTime(seekUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 480, 480)
                    ?: retriever.getScaledFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, 480, 480)
            } else {
                retriever.getFrameAtTime(seekUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                    ?: retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
            if (bmp != null) {
                val bw = bmp.width.coerceAtLeast(1)
                val bh = bmp.height.coerceAtLeast(1)
                val maxEdge = 480
                val scaled = if (bw <= maxEdge && bh <= maxEdge) {
                    bmp
                } else {
                    val (targetW, targetH) = if (bw >= bh) {
                        val tw = minOf(bw, maxEdge)
                        val th = ((tw.toDouble() * bh) / bw).toInt().coerceAtLeast(1)
                        tw to th
                    } else {
                        val th = minOf(bh, maxEdge)
                        val tw = ((th.toDouble() * bw) / bh).toInt().coerceAtLeast(1)
                        tw to th
                    }
                    Bitmap.createScaledBitmap(bmp, targetW, targetH, true)
                }
                FileOutputStream(thumbFile).use { fos ->
                    scaled.compress(Bitmap.CompressFormat.JPEG, 90, fos)
                }
                if (scaled != bmp) scaled.recycle()
                bmp.recycle()
                if (thumbFile.exists()) out["thumbPath"] = thumbFile.absolutePath
            }
        } catch (_: Throwable) {
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
            }
        }
        return out
    }

    private fun setDataSourceSafe(retriever: MediaMetadataRetriever, path: String) {
        try {
            retriever.setDataSource(path)
        } catch (_: Throwable) {
            FileInputStream(path).use { fis ->
                retriever.setDataSource(fis.fd)
            }
        }
    }

    private fun moveFileRobust(src: File, dst: File): Boolean {
        val parent = dst.parentFile
        if (parent != null && !parent.exists()) parent.mkdirs()
        if (src.absolutePath == dst.absolutePath) return src.exists()
        if (src.renameTo(dst)) return true
        return try {
            FileInputStream(src).use { input ->
                FileOutputStream(dst).use { output ->
                    val buf = ByteArray(1024 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        output.write(buf, 0, n)
                    }
                    output.fd.sync()
                }
            }
            if (dst.exists() && dst.length() == src.length()) {
                src.delete()
                true
            } else {
                dst.delete()
                false
            }
        } catch (_: Throwable) {
            try {
                if (dst.exists() && dst.length() != src.length()) dst.delete()
            } catch (_: Throwable) {
            }
            false
        }
    }

    private fun moveAndHideMediaFile(origPath: String, vaultPath: String): Boolean {
        if (origPath.isEmpty() || vaultPath.isEmpty()) return false
        val src = File(origPath)
        val dst = File(vaultPath)
        if (!src.exists()) return dst.exists()
        val vaultDir = dst.parentFile
        if (vaultDir != null) {
            if (!vaultDir.exists()) vaultDir.mkdirs()
            val nomedia = File(vaultDir, ".nomedia")
            if (!nomedia.exists()) {
                try {
                    nomedia.createNewFile()
                } catch (_: Throwable) {
                }
            }
        }
        val moved = moveFileRobust(src, dst)
        if (moved) {
            try {
                contentResolver.delete(
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                    "${MediaStore.MediaColumns.DATA} = ?",
                    arrayOf(origPath)
                )
            } catch (_: Throwable) {
            }
            try {
                contentResolver.delete(
                    MediaStore.Files.getContentUri("external"),
                    "${MediaStore.MediaColumns.DATA} = ?",
                    arrayOf(origPath)
                )
            } catch (_: Throwable) {
            }
            try {
                MediaScannerConnection.scanFile(this, arrayOf(origPath), null, null)
            } catch (_: Throwable) {
            }
        }
        return moved
    }

    private fun restoreHiddenMediaFile(vaultPath: String, origPath: String): Boolean {
        if (vaultPath.isEmpty() || origPath.isEmpty()) return false
        val src = File(vaultPath)
        val dst = File(origPath)
        if (!src.exists()) return dst.exists()
        val restored = moveFileRobust(src, dst)
        if (restored) {
            try {
                MediaScannerConnection.scanFile(this, arrayOf(origPath), null, null)
            } catch (_: Throwable) {
            }
        }
        return restored
    }

    private fun removeFromMediaStore(path: String) {
        try {
            contentResolver.delete(
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
                "${MediaStore.MediaColumns.DATA} = ?",
                arrayOf(path)
            )
        } catch (_: Throwable) {
        }
        try {
            contentResolver.delete(
                MediaStore.Files.getContentUri("external"),
                "${MediaStore.MediaColumns.DATA} = ?",
                arrayOf(path)
            )
        } catch (_: Throwable) {
        }
    }

    private fun deleteMediaFilePermanently(path: String): Boolean {
        if (path.isEmpty()) return false
        val target = File(path)
        if (target.exists() && !target.delete()) {
            return false
        }
        removeFromMediaStore(path)
        try {
            MediaScannerConnection.scanFile(this, arrayOf(path), null, null)
        } catch (_: Throwable) {
        }
        return !target.exists()
    }

    private fun moveMediaFileToFolder(srcPath: String, dstPath: String): Boolean {
        if (srcPath.isEmpty() || dstPath.isEmpty()) return false
        val src = File(srcPath)
        val dst = File(dstPath)
        if (!src.exists()) return false
        val moved = moveFileRobust(src, dst)
        if (moved) {
            removeFromMediaStore(srcPath)
            try {
                MediaScannerConnection.scanFile(this, arrayOf(srcPath, dstPath), null, null)
            } catch (_: Throwable) {
            }
        }
        return moved
    }

    private fun createFolderDir(folderPath: String): Boolean {
        if (folderPath.isEmpty()) return false
        return try {
            val d = File(folderPath)
            if (!d.exists()) d.mkdirs()
            d.exists() && d.isDirectory
        } catch (_: Throwable) {
            false
        }
    }

    private fun isProtectedStorageRoot(path: String): Boolean {
        val norm = path.trimEnd('/')
        return norm.isEmpty() ||
            norm == "/storage" ||
            norm == "/storage/emulated" ||
            norm == "/storage/emulated/0" ||
            norm == "/sdcard"
    }

    private fun deleteFolderRecursively(folderPath: String): Boolean {
        if (isProtectedStorageRoot(folderPath)) return false
        return try {
            val dir = File(folderPath)
            if (!dir.exists() || !dir.isDirectory) return false
            val filesToDrop = ArrayList<String>()
            dir.walkBottomUp().forEach { f ->
                if (f.isFile) filesToDrop.add(f.absolutePath)
            }
            val ok = dir.deleteRecursively()
            if (ok) {
                for (fp in filesToDrop) removeFromMediaStore(fp)
                try {
                    MediaScannerConnection.scanFile(this, filesToDrop.toTypedArray(), null, null)
                } catch (_: Throwable) {
                }
            }
            ok
        } catch (_: Throwable) {
            false
        }
    }

    private fun renameFolderDir(srcPath: String, dstPath: String): Boolean {
        if (isProtectedStorageRoot(srcPath) || dstPath.isEmpty()) return false
        return try {
            val src = File(srcPath)
            val dst = File(dstPath)
            if (!src.exists() || !src.isDirectory || dst.exists()) return false
            val oldFiles = ArrayList<String>()
            src.walkTopDown().forEach { f -> if (f.isFile) oldFiles.add(f.absolutePath) }
            val ok = src.renameTo(dst)
            if (ok) {
                val newFiles = oldFiles.map { dstPath + it.removePrefix(srcPath) }
                for (fp in oldFiles) removeFromMediaStore(fp)
                try {
                    MediaScannerConnection.scanFile(this, (oldFiles + newFiles).toTypedArray(), null, null)
                } catch (_: Throwable) {
                }
            }
            ok
        } catch (_: Throwable) {
            false
        }
    }

    private fun seekDirForPath(path: String): File {
        val hash = MessageDigest.getInstance("MD5").digest(path.toByteArray())
            .joinToString("") { "%02x".format(it) }.take(16)
        return File(File(cacheDir, "seek_sb"), hash)
    }

    private fun decodeScaledThumbBytes(retriever: MediaMetadataRetriever, posMs: Long): ByteArray? {
        val bmp = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            retriever.getScaledFrameAtTime(
                posMs * 1000L,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                192,
                108
            )
        } else {
            retriever.getFrameAtTime(
                posMs * 1000L,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC
            )?.let { raw ->
                val s = Bitmap.createScaledBitmap(raw, 192, 108, true)
                if (s != raw) raw.recycle()
                s
            }
        } ?: return null
        val baos = ByteArrayOutputStream()
        bmp.compress(Bitmap.CompressFormat.JPEG, 62, baos)
        bmp.recycle()
        return baos.toByteArray()
    }

    private fun loadCachedStoryboard(path: String): Map<Int, ByteArray> {
        val out = HashMap<Int, ByteArray>()
        if (path.isEmpty()) return out
        try {
            val dir = seekDirForPath(path)
            if (!dir.exists()) return out
            val files = dir.listFiles() ?: return out
            for (f in files) {
                if (!f.name.endsWith(".jpg")) continue
                val sec = f.nameWithoutExtension.toIntOrNull() ?: continue
                if (f.length() > 120) {
                    out[sec] = f.readBytes()
                }
            }
        } catch (_: Throwable) {
        }
        return out
    }

    private fun startStoryboardWarmup(path: String, durationMs: Long) {
        val myToken = ++storyboardToken
        if (path.isEmpty() || durationMs < 15_000L) return
        storyboardExecutor.execute {
            val prevPriority = Thread.currentThread().priority
            Thread.currentThread().priority = Thread.MIN_PRIORITY
            var sbRetriever: MediaMetadataRetriever? = null
            try {
                val dir = seekDirForPath(path)
                val doneFlag = File(dir, ".done")
                if (doneFlag.exists()) return@execute
                Thread.sleep(1100L)
                if (storyboardToken != myToken) return@execute
                if (!dir.exists()) dir.mkdirs()

                val r = MediaMetadataRetriever()
                setDataSourceSafe(r, path)
                sbRetriever = r

                val totalSteps = 24
                for (i in 1..totalSteps) {
                    if (storyboardToken != myToken) break
                    while (storyboardToken == myToken &&
                        (System.currentTimeMillis() - lastLiveSeekAtMs) < 1200L
                    ) {
                        Thread.sleep(180L)
                    }
                    if (storyboardToken != myToken) break

                    val posMs = (durationMs * i) / (totalSteps + 1)
                    val sec = (posMs / 1000L).toInt()
                    val outFile = File(dir, "$sec.jpg")
                    val bytes = if (outFile.exists() && outFile.length() > 120) {
                        outFile.readBytes()
                    } else {
                        val b = decodeScaledThumbBytes(r, posMs)
                        if (b != null && b.isNotEmpty()) {
                            try {
                                FileOutputStream(outFile).use { it.write(b) }
                            } catch (_: Throwable) {
                            }
                        }
                        b
                    }
                    if (bytes != null && storyboardToken == myToken) {
                        mainHandler.post {
                            mediaChannel?.invokeMethod(
                                "onSeekThumb",
                                mapOf("path" to path, "sec" to sec, "bytes" to bytes)
                            )
                        }
                    }
                    Thread.sleep(45L)
                }
                if (storyboardToken == myToken) {
                    try {
                        doneFlag.writeText("1")
                    } catch (_: Throwable) {
                    }
                }
            } catch (_: Throwable) {
            } finally {
                try {
                    sbRetriever?.release()
                } catch (_: Throwable) {
                }
                Thread.currentThread().priority = prevPriority
            }
        }
    }

    private fun extractSeekFrameBytes(path: String, posMs: Long): ByteArray? {
        if (path.isEmpty()) return null
        val secKey = (posMs / 1000L).toInt()
        val cacheFile = File(seekDirForPath(path), "$secKey.jpg")
        try {
            if (cacheFile.exists() && cacheFile.length() > 120) {
                return cacheFile.readBytes()
            }
        } catch (_: Throwable) {
        }

        mainHandler.removeCallbacks(seekReleaseRunnable)
        val bytes = synchronized(seekLock) {
            try {
                if (seekRetrieverPath != path || seekRetriever == null) {
                    try {
                        seekRetriever?.release()
                    } catch (_: Throwable) {
                    }
                    val r = MediaMetadataRetriever()
                    setDataSourceSafe(r, path)
                    seekRetriever = r
                    seekRetrieverPath = path
                }
                val r = seekRetriever ?: return@synchronized null
                val outBytes = decodeScaledThumbBytes(r, posMs) ?: return@synchronized null
                try {
                    val dir = cacheFile.parentFile
                    if (dir != null && !dir.exists()) dir.mkdirs()
                    FileOutputStream(cacheFile).use { it.write(outBytes) }
                } catch (_: Throwable) {
                }
                outBytes
            } catch (_: Throwable) {
                try {
                    seekRetriever?.release()
                } catch (_: Throwable) {
                }
                seekRetriever = null
                seekRetrieverPath = ""
                null
            }
        }
        mainHandler.postDelayed(seekReleaseRunnable, 2500L)
        return bytes
    }

    override fun onDestroy() {
        ++storyboardToken
        mainHandler.removeCallbacks(seekReleaseRunnable)
        releaseSeekRetriever()
        super.onDestroy()
    }

    private fun launchApkInstaller(apkPath: String): String {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                val permIntent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    android.net.Uri.parse("package:$packageName")
                ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
                startActivity(permIntent)
                return "permission_needed"
            }
            val file = File(apkPath)
            if (!file.exists()) return "missing_file"
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            "ok"
        } catch (e: Throwable) {
            "error:${e.message ?: "failed"}"
        }
    }
}
