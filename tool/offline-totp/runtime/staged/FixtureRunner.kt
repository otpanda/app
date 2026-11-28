package org.otpanda.totp.fixture

import android.app.Instrumentation
import android.os.Bundle
import org.otpanda.totp.Fixture
import org.otpanda.totp.FixtureJournal
import org.otpanda.totp.FixtureStaged
import org.otpanda.totp.FixtureV2
import org.otpanda.totp.FixtureV3

// DEBUG/TEST ONLY instrumentation for the staged-seed/sign-out device fixture APK (run-staged-fixture.sh). Phases: st-* (vault), sj-* (canonical composition journal).
class FixtureRunner : Instrumentation() {
    private var phase = ""
    override fun onCreate(arguments: Bundle?) { phase = arguments?.getString("phase") ?: ""; super.onCreate(arguments); start() }
    override fun onStart() {
        var code = 0
        fun emit(line: String) { sendStatus(0, Bundle().apply { putString("stream", line + "\n") }) }
        try { if (phase.startsWith("st-")) FixtureStaged(targetContext, ::emit).run(phase) else if (phase.startsWith("sj-")) FixtureJournal(targetContext, ::emit).run(phase) else if (phase.startsWith("v3-")) FixtureV3(targetContext, ::emit).run(phase) else if (phase.startsWith("v2-")) FixtureV2(targetContext, ::emit).run(phase) else Fixture(targetContext, ::emit).run(phase) }
        catch (e: Throwable) { code = 1; emit("FIXTURE api=${android.os.Build.VERSION.SDK_INT} FAIL ${e.javaClass.simpleName}: ${e.message}") }
        finish(if (code == 0) -1 else 1, Bundle())
    }
}
