package app.otpanda.physicalfixture

import android.app.Instrumentation
import android.os.Bundle
import app.otpanda.FixturePhysicalRetirement
import app.otpanda.FixtureClosurePhysical

/** Disposable test APK only. No production application or user account. */
class PhysicalFixtureRunner : Instrumentation() {
    private var phase = ""
    override fun onCreate(arguments: Bundle?) { phase = arguments?.getString("phase") ?: ""; super.onCreate(arguments); start() }
    override fun onStart() {
        fun emit(line: String) { sendStatus(0, Bundle().apply { putString("stream", line + "\n") }) }
        var code = -1
        try { if (phase.startsWith("cl-")) FixtureClosurePhysical(targetContext, ::emit).run(phase) else FixturePhysicalRetirement(targetContext, ::emit).run(phase) }
        catch (e: Throwable) { code = 1; emit("FIXTURE api=${android.os.Build.VERSION.SDK_INT} FAIL physical ${e.javaClass.simpleName}") }
        finish(code, Bundle())
    }
}
