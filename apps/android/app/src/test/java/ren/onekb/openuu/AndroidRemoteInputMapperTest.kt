package ren.onekb.openuu

import android.view.PointerIcon as AndroidPointerIcon
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AndroidRemoteInputMapperTest {

    @Test
    fun resolveRemotePointerIconType_mapsIBeamAndDesktopCursors() {
        assertEquals(AndroidPointerIcon.TYPE_TEXT, resolveRemotePointerIconType("ibeam"))
        assertEquals(AndroidPointerIcon.TYPE_TEXT, resolveRemotePointerIconType("text"))
        assertEquals(AndroidPointerIcon.TYPE_TEXT, resolveRemotePointerIconType("  IBeam "))
        assertEquals(AndroidPointerIcon.TYPE_HAND, resolveRemotePointerIconType("pointing_hand"))
        assertEquals(AndroidPointerIcon.TYPE_HAND, resolveRemotePointerIconType("pointer"))
        assertEquals(AndroidPointerIcon.TYPE_HORIZONTAL_DOUBLE_ARROW, resolveRemotePointerIconType("resize_lr"))
        assertEquals(AndroidPointerIcon.TYPE_VERTICAL_DOUBLE_ARROW, resolveRemotePointerIconType("resize_ud"))
        assertEquals(AndroidPointerIcon.TYPE_GRAB, resolveRemotePointerIconType("open_hand"))
        assertEquals(AndroidPointerIcon.TYPE_GRABBING, resolveRemotePointerIconType("closed_hand"))
        assertEquals(AndroidPointerIcon.TYPE_CROSSHAIR, resolveRemotePointerIconType("crosshair"))
        assertEquals(AndroidPointerIcon.TYPE_ARROW, resolveRemotePointerIconType("arrow"))
        assertEquals(AndroidPointerIcon.TYPE_ARROW, resolveRemotePointerIconType(""))
        assertEquals(AndroidPointerIcon.TYPE_ARROW, resolveRemotePointerIconType("unknown"))
    }

    @Test
    fun isRemoteMacHost_detectsMacAndDefault() {
        assertTrue(isRemoteMacHost(""))
        assertTrue(isRemoteMacHost("macos"))
        assertTrue(isRemoteMacHost("Darwin"))
        assertFalse(isRemoteMacHost("windows"))
        assertFalse(isRemoteMacHost("linux"))
        assertFalse(isRemoteMacHost("android"))
    }

    @Test
    fun resolveHardwareMacModifiers_mapsCtrlToCommandForMacHostAndKeepsMetaAsCommand() {
        assertEquals(
            MacModifiers.COMMAND,
            resolveHardwareMacModifiers(
                shiftPressed = false,
                ctrlPressed = true,
                altPressed = false,
                metaPressed = false,
                mapCtrlToMacCommand = true
            )
        )
        assertEquals(
            MacModifiers.COMMAND,
            resolveHardwareMacModifiers(
                shiftPressed = false,
                ctrlPressed = false,
                altPressed = false,
                metaPressed = true,
                mapCtrlToMacCommand = true
            )
        )
        assertEquals(
            MacModifiers.COMMAND or MacModifiers.SHIFT,
            resolveHardwareMacModifiers(
                shiftPressed = true,
                ctrlPressed = true,
                altPressed = false,
                metaPressed = false,
                mapCtrlToMacCommand = true
            )
        )
    }

    @Test
    fun resolveHardwareMacModifiers_preservesRawControlForNonMacHost() {
        assertEquals(
            MacModifiers.CONTROL,
            resolveHardwareMacModifiers(
                shiftPressed = false,
                ctrlPressed = true,
                altPressed = false,
                metaPressed = false,
                mapCtrlToMacCommand = false
            )
        )
        assertEquals(
            MacModifiers.COMMAND or MacModifiers.OPTION,
            resolveHardwareMacModifiers(
                shiftPressed = false,
                ctrlPressed = false,
                altPressed = true,
                metaPressed = true,
                mapCtrlToMacCommand = false
            )
        )
    }

    @Test
    fun resolveContextMenuShortcut_mapsSelectAllAndEditActionsByHostOs() {
        assertEquals(MacKeyCodes.A to MacModifiers.COMMAND, resolveContextMenuShortcut(android.R.id.selectAll, true))
        assertEquals(MacKeyCodes.A to MacModifiers.CONTROL, resolveContextMenuShortcut(android.R.id.selectAll, false))
        assertEquals(MacKeyCodes.C to MacModifiers.COMMAND, resolveContextMenuShortcut(android.R.id.copy, true))
        assertEquals(MacKeyCodes.X to MacModifiers.CONTROL, resolveContextMenuShortcut(android.R.id.cut, false))
        assertEquals(MacKeyCodes.V to MacModifiers.COMMAND, resolveContextMenuShortcut(android.R.id.paste, true))
        assertEquals(
            MacKeyCodes.Z to (MacModifiers.COMMAND or MacModifiers.SHIFT),
            resolveContextMenuShortcut(android.R.id.redo, true)
        )
        assertEquals(MacKeyCodes.Y to MacModifiers.CONTROL, resolveContextMenuShortcut(android.R.id.redo, false))
        assertNull(resolveContextMenuShortcut(0, true))
    }

    @Test
    fun isRemoteTextInputCursor_andAutoImeReceiptEvaluation() {
        assertTrue(isRemoteTextInputCursor("ibeam"))
        assertTrue(isRemoteTextInputCursor("  IBeam "))
        assertTrue(isRemoteTextInputCursor("text"))
        assertFalse(isRemoteTextInputCursor("arrow"))
        assertFalse(isRemoteTextInputCursor("pointing_hand"))

        assertEquals("OPEN", evaluateAutoImeCursorReceipt("ibeam", elapsedSinceTapMs = 25L))
        assertEquals("OPEN", evaluateAutoImeCursorReceipt("ibeam", elapsedSinceTapMs = 110L))
        assertEquals("WAIT", evaluateAutoImeCursorReceipt("arrow", elapsedSinceTapMs = 30L))
        assertEquals("CANCEL", evaluateAutoImeCursorReceipt("arrow", elapsedSinceTapMs = 150L))
        assertEquals("CANCEL", evaluateAutoImeCursorReceipt("ibeam", elapsedSinceTapMs = 650L))
    }

    @Test
    fun computeImeCanvasLiftPx_liftsOnlyWhenTappedPointOccludedByKeyboard() {
        // Top input field (normY = 0.2) is well above keyboard -> zero lift
        assertEquals(
            0f,
            computeImeCanvasLiftPx(
                containerHeightPx = 2000f,
                videoTopPx = 100f,
                videoHeightPx = 1800f,
                effectiveScale = 1f,
                userPanY = 0f,
                focusNormY = 0.2f,
                bottomOccludedPx = 850f,
                clearancePx = 60f
            ),
            0.01f
        )

        // Bottom input field (normY = 0.9 -> y = 1720) occluded by keyboard (safeBottom = 2000 - 850 - 60 = 1090) -> lift 630px
        assertEquals(
            630f,
            computeImeCanvasLiftPx(
                containerHeightPx = 2000f,
                videoTopPx = 100f,
                videoHeightPx = 1800f,
                effectiveScale = 1f,
                userPanY = 0f,
                focusNormY = 0.9f,
                bottomOccludedPx = 850f,
                clearancePx = 60f
            ),
            0.01f
        )
    }
}
