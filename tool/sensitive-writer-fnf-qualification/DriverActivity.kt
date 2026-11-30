package org.otpanda.qualify.sensitive_writer_fnf
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.os.Handler
import android.os.Looper
import org.otpanda.sensitive.*

/** Disposable generated fixture only. Production startup untouched. */
class MainActivity:FlutterActivity(){
 override fun configureFlutterEngine(engine:FlutterEngine){
  super.configureFlutterEngine(engine)
  MethodChannel(engine.dartExecutor.binaryMessenger,"org.otpanda.qualify/driver").setMethodCallHandler{call,result->
   if(call.method=="writerFnf"){
    Thread{
     try{val reply=WriterFnfQualification.run(this);Handler(Looper.getMainLooper()).post{result.success(reply)}}
     catch(e:Throwable){Handler(Looper.getMainLooper()).post{result.error("writer-fnf",e.javaClass.simpleName,e.stackTraceToString())}}
    }.start()
   } else result.notImplemented()
  }
 }
}
