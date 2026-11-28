package org.otpanda.totp.fixture

import android.app.Instrumentation
import android.os.Bundle
import org.otpanda.totp.Fixture
import org.otpanda.totp.FixtureV2
import org.otpanda.totp.FixtureV3
import org.otpanda.totp.FixtureV4

// DEBUG/TEST ONLY instrumentation for the fixture APK. Not part of the app. Usage: am instrument -w -e phase <name> org.otpanda.totp.fixture/.FixtureRunner
class FixtureRunner : Instrumentation() {
    private var phase = ""
    override fun onCreate(arguments: Bundle?) { phase = arguments?.getString("phase") ?: ""; super.onCreate(arguments); start() }
    override fun onStart() {
        var code = 0
        fun emit(line: String) { sendStatus(0, Bundle().apply { putString("stream", line + "\n") }) }
        try { if (phase.startsWith("fa-")) org.otpanda.totp.FixtureAliasFeasibility(targetContext, ::emit).run(phase) else if (phase.startsWith("cr-")) org.otpanda.totp.FixtureCustodyRetire(targetContext, ::emit).run(phase) else if (phase.startsWith("st-")) org.otpanda.totp.FixtureStaged(targetContext, ::emit).run(phase) else if (phase.startsWith("sj-")) org.otpanda.totp.FixtureJournal(targetContext, ::emit).run(phase) else if (phase.startsWith("v5-")) app.otpanda.FixtureV5(targetContext, ::emit).run(phase) else if (phase.startsWith("v4-")) FixtureV4(targetContext, ::emit).run(phase) else if (phase.startsWith("v3-")) FixtureV3(targetContext, ::emit).run(phase) else if (phase.startsWith("v2-")) FixtureV2(targetContext, ::emit).run(phase) else Fixture(targetContext, ::emit).run(phase) }
        catch (e: Throwable) { code = 1; emit("FIXTURE api=${android.os.Build.VERSION.SDK_INT} FAIL ${e.javaClass.simpleName}: ${e.message}") }
        finish(if (code == 0) -1 else 1, Bundle())
    }
}
