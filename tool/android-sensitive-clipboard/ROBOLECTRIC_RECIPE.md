# SensitiveClipboardHost Robolectric run (framework shadow, not a device)
Used: JDK 11 (JRE only, no javac), Gradle 8.10.2, Kotlin compiler 2.x CLI (K2JVMCompiler), Robolectric 4.11.1.
JDK 11 limits Robolectric to SDK <=33. On JDK 17 an SDK 34 config also becomes possible (not run).

1. Resolve deps (robolectric-deps.gradle, as build.gradle; needs mavenCentral + google()):
   gradle --no-daemon -q copyDeps   # copies to ./deps
   androidx .aar files (monitor, espresso-idling-resource): unzip classes.jar from each into deps/<name>-cls.jar, delete the .aar.
   Resolved jar names: robolectric-deps-list.txt
2. Host classes: compile tool/android-native/main/SensitiveClipboardHost.kt with K2JVMCompiler
   -no-stdlib -cp <android-35 android.jar>:<flutter embedding jar>:kotlin-stdlib.jar -d /tmp/kout
3. Compile test:
   K2JVMCompiler -no-stdlib -cp "deps/*jars:emb.jar:/tmp/kout:kotlin-stdlib.jar:android.jar" -d tout SensitiveClipboardHostRobolectricTest.kt
4. Run (android.jar stubs must be on the classpath; Robolectric swaps in android-all at runtime, downloaded from Maven Central on first run):
   java -cp "tout:deps/*jars:emb.jar:/tmp/kout:kotlin-stdlib.jar:android.jar" org.junit.runner.JUnitCore app.otpanda.HostTest
Result: OK (3 tests). Log: robolectric-run.log
Tests: api33 (platform constant), api32Legacy (legacy key), missingTextLeavesClipboardUntouched.
Not covered: unknown-method reply, SDK 34+, device, real engine.
