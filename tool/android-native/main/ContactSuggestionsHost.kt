package app.otpanda
import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.ContentResolver
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.ContactsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** Android system-contact email suggestions. Just in time: READ_CONTACTS is
 *  requested only when the UI asks for suggestions, and only emails plus
 *  display names are read (no photos, numbers or other fields). A denial, an
 *  interrupted prompt or an empty query answers with an empty list, so manual
 *  entry always works. Queries run off the main thread and are capped at 8
 *  rows in the query itself. */
object ContactSuggestionsHost {
    private const val CHANNEL="app.otpanda/contacts"
    private const val REQ=7007
    private const val LIMIT=8
    private val executor=Executors.newSingleThreadExecutor()
    private val main=Handler(Looper.getMainLooper())
    private var pending:MethodChannel.Result?=null
    private var pendingQuery=""
    private var watching:Application.ActivityLifecycleCallbacks?=null

    fun register(activity:Activity,messenger:BinaryMessenger){
        // A destroyed activity must never wedge a pending permission answer,
        // and the watcher is registered at most once per activity.
        if(watching==null){
            val w=object:Application.ActivityLifecycleCallbacks{
                override fun onActivityDestroyed(a:Activity){
                    if(a!==activity) return
                    activity.application.unregisterActivityLifecycleCallbacks(this)
                    watching=null
                    clear()
                }
                override fun onActivityCreated(a:Activity,s:Bundle?){}
                override fun onActivityStarted(a:Activity){}
                override fun onActivityResumed(a:Activity){}
                override fun onActivityPaused(a:Activity){}
                override fun onActivityStopped(a:Activity){}
                override fun onActivitySaveInstanceState(a:Activity,b:Bundle){}
            }
            watching=w
            activity.application.registerActivityLifecycleCallbacks(w)
        }
        MethodChannel(messenger,CHANNEL).setMethodCallHandler{ call,result ->
            when(call.method){
                "needsPermission" -> result.success(
                    activity.checkSelfPermission(Manifest.permission.READ_CONTACTS)!=PackageManager.PERMISSION_GRANTED)
                "suggest" -> {
                    val query=(call.argument<String>("query")?:"").take(200)
                    when{
                        activity.checkSelfPermission(Manifest.permission.READ_CONTACTS)==PackageManager.PERMISSION_GRANTED ->
                            lookupAsync(activity,query,result)
                        pending!=null -> result.success(emptyList<Map<String,String>>())
                        else -> {
                            pending=result;pendingQuery=query
                            activity.requestPermissions(arrayOf(Manifest.permission.READ_CONTACTS),REQ)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    /** Must be forwarded from MainActivity.onRequestPermissionsResult. */
    fun onPermissionResult(activity:Activity,requestCode:Int,grantResults:IntArray){
        if(requestCode!=REQ) return
        val r=pending?:return
        pending=null
        if(grantResults.firstOrNull()==PackageManager.PERMISSION_GRANTED) lookupAsync(activity,pendingQuery,r)
        else main.post{r.success(emptyList<Map<String,String>>())}
    }

    private fun clear(){
        val r=pending?:return
        pending=null
        main.post{r.success(emptyList<Map<String,String>>())}
    }

    private fun lookupAsync(activity:Activity,query:String,result:MethodChannel.Result){
        executor.execute{
            // No throwable may escape the executor thread or leave the Dart
            // future unanswered; nothing about the query or contacts is logged.
            val rows=try{lookup(activity,query)}catch(_:Throwable){emptyList()}
            main.post{try{result.success(rows)}catch(_:Throwable){}}
        }
    }

    private fun lookup(activity:Activity,query:String):List<Map<String,String?>>{
        val q=query.trim()
        val projection=arrayOf(
            ContactsContract.CommonDataKinds.Email.ADDRESS,
            ContactsContract.CommonDataKinds.Email.DISPLAY_NAME)
        val sort=ContactsContract.CommonDataKinds.Email.DISPLAY_NAME+" COLLATE NOCASE"
        val cursor=if(Build.VERSION.SDK_INT>=26){
            val args=Bundle()
            if(q.isNotEmpty()){
                args.putString(ContentResolver.QUERY_ARG_SQL_SELECTION,
                    "${ContactsContract.CommonDataKinds.Email.ADDRESS} LIKE ? OR ${ContactsContract.CommonDataKinds.Email.DISPLAY_NAME} LIKE ?")
                args.putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS,arrayOf("%$q%","%$q%"))
            }
            args.putString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER,sort)
            args.putInt(ContentResolver.QUERY_ARG_LIMIT,LIMIT)
            activity.contentResolver.query(ContactsContract.CommonDataKinds.Email.CONTENT_URI,projection,args,null)
        }else{
            @Suppress("DEPRECATION")
            val selection=if(q.isEmpty()) null
                else "${ContactsContract.CommonDataKinds.Email.ADDRESS} LIKE ? OR ${ContactsContract.CommonDataKinds.Email.DISPLAY_NAME} LIKE ?"
            val selArgs=if(q.isEmpty()) null else arrayOf("%$q%","%$q%")
            activity.contentResolver.query(ContactsContract.CommonDataKinds.Email.CONTENT_URI,projection,selection,selArgs,"$sort LIMIT $LIMIT")
        }?:return emptyList()
        val out=ArrayList<Map<String,String?>>()
        cursor.use{ c ->
            val seen=HashSet<String>()
            while(c.moveToNext()&&out.size<LIMIT){
                val email=c.getString(0)?.trim()?.take(320)?:continue
                if(email.isEmpty()||!seen.add(email.lowercase())) continue
                out.add(mapOf("email" to email,"name" to c.getString(1)?.trim()?.take(120)))
            }
        }
        return out
    }
}
