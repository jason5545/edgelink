package com.edgelink.app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PhotoSyncSourceTest {
    @Test
    fun acceptsCameraPhotosAndVideos() {
        for (directory in listOf("DCIM/Camera/", "DCIM/Camera", "dcim/CAMERA/")) {
            assertTrue(PhotoSyncSource.accepts(directory, isVideo = false))
            assertTrue(PhotoSyncSource.accepts(directory, isVideo = true))
        }
    }

    @Test
    fun acceptsScreenshotsButNotScreenRecordings() {
        for (directory in listOf("Pictures/Screenshots/", "DCIM/Screenshots/", "Pictures/ScreenShots")) {
            assertTrue(PhotoSyncSource.accepts(directory, isVideo = false))
            assertFalse(PhotoSyncSource.accepts(directory, isVideo = true))
        }
    }

    @Test
    fun rejectsDownloadsAndUnrelatedOrUnknownFolders() {
        for (directory in listOf(
            "Download/", "/", "Movies/", "Pictures/Messenger/", "Download/DCIM/Camera/",
            "DCIM/Camera/Edited/", "DCIM/Camera2/", "Pictures/Screenshots.backup/",
            "Pictures/Screenshots/../Download/", "", null
        )) {
            assertFalse(directory, PhotoSyncSource.accepts(directory, isVideo = false))
            assertFalse(directory, PhotoSyncSource.accepts(directory, isVideo = true))
        }
    }

    @Test
    fun legacyPathsMustBeDirectChildrenOfAnAllowedFolder() {
        val root = "/storage/emulated/0"
        assertTrue(PhotoSyncSource.accepts("$root/DCIM/Camera/VID.mp4", true, root))
        assertTrue(PhotoSyncSource.accepts("$root/Pictures/Screenshots/Screenshot.png", false, root))
        assertFalse(PhotoSyncSource.accepts("$root/Pictures/Screenshots/recording.mp4", true, root))
        assertFalse(PhotoSyncSource.accepts("$root/Download/concert.mkv", true, root))
        assertFalse(PhotoSyncSource.accepts("$root/Download/DCIM/Camera/IMG.jpg", false, root))
        assertFalse(PhotoSyncSource.accepts("${root}1/DCIM/Camera/IMG.jpg", false, root))
        assertFalse(PhotoSyncSource.accepts(null, false, root))
    }
}
