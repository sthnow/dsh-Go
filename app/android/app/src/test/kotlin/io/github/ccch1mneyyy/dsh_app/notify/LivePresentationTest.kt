package io.github.ccch1mneyyy.dsh_app.notify

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class LivePresentationTest {
    private val run = LiveContent(
        LiveContent.Kind.RUNNING, "一条很长的会话标题", "正在干活", "干活中", "DSH 正在干活",
        sinceMs = 1_793_000_000_000L, mood = "working", host = "local", sessionId = "run",
        taskProgress = LiveTaskProgress(2, 5, isTimeline = false),
    )

    @Test fun conversationTitleAndStatusStayVisibleWhileTheMeasuredRunAnimates() {
        val content = LiveContent.fromMap(
            mapOf("kind" to "running", "title" to run.title, "chip" to "思考中", "publicText" to run.publicText),
            mapOf("taskProgress" to mapOf("kind" to "checklist", "value" to 2, "max" to 5, "step" to "校验签名")),
        )!!
        val card = LivePresentation.of(content, locked = false, workingLabel = "执行中", progressLine = "已完成 2/5 项")
        assertEquals("思考中", card.shortStatus)
        assertEquals(run.title, card.title)
        assertEquals("思考中 · 校验签名\n已完成 2/5 项", card.body)
        assertNull(card.progress)
        assertTrue(card.indeterminate)
        assertTrue(card.hasBar)
        assertTrue(card.showActions)
        val locked = LivePresentation.of(content, locked = true, workingLabel = "执行中")
        assertEquals("思考中 · 2/5", locked.body)
        assertTrue(locked.hasBar)
        assertFalse(locked.body.contains("校验签名"))
        assertFalse(locked.showActions)
    }

    @Test fun criticalTextUsesTheMeasuredTimelinePercentWithoutChangingTheExpandedStatus() {
        val content = LiveContent.fromMap(
            mapOf("kind" to "running", "title" to run.title, "chip" to "思考中"),
            mapOf("taskProgress" to mapOf("kind" to "timeline", "value" to 94, "max" to 100, "step" to "私有步骤")),
        )!!
        val card = LivePresentation.of(content, locked = false, workingLabel = "执行中")
         assertEquals("94%思考中", card.shortCriticalText)
        assertEquals("思考中", card.shortStatus)
        assertEquals("思考中 · 私有步骤\n94%", card.body)
        assertTrue(card.indeterminate)
        val locked = LivePresentation.of(content, locked = true, workingLabel = "执行中")
        assertEquals("思考中", locked.shortCriticalText)
        assertEquals("思考中 · 94%", locked.body)
    }

    @Test fun noActiveStepKeepsTheConversationAndProgressSeparate() {
        val card = LivePresentation.of(run, locked = false, workingLabel = "执行中")
         assertEquals("40%执行中", card.shortCriticalText)
        assertEquals("执行中", card.shortStatus)
        assertEquals(run.title, card.title)
        assertEquals("执行中\n2/5", card.body)
        assertNull(card.progress)
        assertTrue(card.indeterminate)
        assertTrue(card.hasBar)
        assertTrue(card.showActions)
    }

    @Test fun unknownProgressKeepsTheWorkingIndicatorButNeverFillsIt() {
        val card = LivePresentation.of(run.copy(taskProgress = null), locked = false, workingLabel = "执行中")
        assertEquals("执行中", card.shortCriticalText)
        assertEquals(run.title, card.title)
        assertEquals("执行中", card.body)
        assertTrue(card.indeterminate)
        assertTrue(card.hasBar)
        assertNull(card.progress)
    }

    @Test fun longConversationTitleIsCondensedToOneLineBeforeItsBar() {
        val long = "构建新版\n" + "需要测试的说明".repeat(7)
        val card = LivePresentation.of(run.copy(title = long, taskProgress = null), false, "执行中")
        assertTrue(card.title.startsWith("构建新版 "))
        assertTrue(card.title.endsWith("…"))
        assertFalse(card.title.contains('\n'))
        assertTrue(card.title.length < long.length)
    }

    @Test fun lockscreenPublicVersionShowsNumericProgressButNeverAStepOrControls() {
        val card = LivePresentation.of(run.copy(taskProgress = run.taskProgress?.copy(step = "private")), locked = true, workingLabel = "执行中")
        assertEquals("DSH Go", card.title)
        assertEquals("执行中 · 2/5", card.body)
        assertFalse(card.body.contains("private"))
        assertFalse(card.showActions)
        assertTrue(card.indeterminate)
    }

    @Test fun optedInTitleDoesNotRevealWaitingDetailsOrEnableActions() {
        val waiting = run.copy(kind = LiveContent.Kind.WAITING, text = "private request", question = true,
            chip = "待回答", taskProgress = null)
        val public = LivePresentation.of(waiting, true, "执行中", unlockHint = "等你回答 · 解锁后回复")
        val visible = LivePresentation.of(waiting, true, "执行中", showLockedTitle = true, unlockHint = public.body)
        assertEquals("DSH Go", public.title)
        assertEquals(run.title, visible.title)
        assertEquals("等你回答 · 解锁后回复", visible.body)
        assertFalse(visible.showActions)
        assertTrue(visible.pausedBar)
        assertFalse(visible.indeterminate)
        assertNull(visible.progress)
    }

    @Test fun terminalCardsIgnoreOldProgressAndNeverPublishPrivateTextOnLockScreen() {
        val finished = run.copy(kind = LiveContent.Kind.STOPPED, text = "已停止", publicText = "已停止", chip = "停止")
        for (locked in listOf(true, false)) {
            val card = LivePresentation.of(finished, locked, "执行中", progressLine = "已完成 2/5 项")
            assertEquals("停止", card.shortCriticalText)
            assertEquals("已停止", card.body)
            assertFalse(card.hasBar)
            assertFalse(card.showActions)
        }
    }

    @Test fun waitingCardsKeepStillAndPreserveTheFullPromptAfterUnlock() {
        val card = LivePresentation.of(
            run.copy(kind = LiveContent.Kind.WAITING, chip = "待确认", text = "审批详情"),
            locked = false, workingLabel = "执行中",
        )
        assertEquals(run.title, card.title)
        assertEquals("待确认 · 2/5\n审批详情", card.body)
        assertEquals("待确认", card.shortCriticalText)
        assertTrue(card.hasBar)
        assertFalse(card.indeterminate)
        assertTrue(card.showActions)
        val paused = LivePresentation.of(
            run.copy(kind = LiveContent.Kind.PHONE, phonePaused = true), locked = false, workingLabel = "执行中",
        )
        assertFalse(paused.hasBar)
        assertEquals(run.chip, paused.shortCriticalText)
        assertTrue(paused.showActions)
        assertFalse(LivePresentation.of(run.copy(kind = LiveContent.Kind.FAILED), false, "执行中").hasBar)
    }

    @Test fun acceptsOnlyRealCountsOrTimelinePercentagesOnTheChannel() {
        val data = mapOf("kind" to "running", "title" to "Session")
        fun from(value: Any, max: Any, kind: String = "checklist") = LiveContent.fromMap(
            data, mapOf("taskProgress" to mapOf("value" to value, "max" to max, "kind" to kind)),
        )!!.taskProgress
        assertEquals("0/5", from(0, 5)?.label)
        assertEquals("5/5", from(5, 5L)?.label)
        assertEquals("41%", from(41, 100, "timeline")?.label)
        assertNull(from(6, 5))
        assertNull(from(-1, 5))
        assertNull(from(0, 0))
        assertNull(from(0, 4_294_967_297L))
        assertNull(from(0.2, 5))
        assertNull(from(1, 5, "timeline"))
        assertNull(from(1, 5, "guessed"))
    }

    @Test fun compactCountUsesWholePercentWithoutOverflowOrRoundingUpToDone() {
        fun critical(value: Int, max: Int) = LivePresentation.of(
            run.copy(taskProgress = LiveTaskProgress(value, max, isTimeline = false)), false, "执行中",
        ).shortCriticalText
         assertEquals("0%执行中", critical(0, 5))
         assertEquals("66%执行中", critical(2, 3))
         assertEquals("99%执行中", critical(Int.MAX_VALUE - 1, Int.MAX_VALUE))
        assertEquals("100%", critical(Int.MAX_VALUE, Int.MAX_VALUE))
    }

    @Test fun overlongStatusLeavesTheWholePercentRatherThanAClippedWord() {
        val card = LivePresentation.of(run.copy(mood = "thinking", focusChip = "Think"), false, "Work")
        assertEquals("40%", card.shortCriticalText)
        assertEquals("Think", card.shortStatus)
    }
}
