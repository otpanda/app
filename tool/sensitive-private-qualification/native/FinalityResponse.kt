package org.otpanda.sensitive

/** Unmounted parsing only. No key deletion, journal mutation or eligibility grant. */
internal object FinalityResponse {
    data class Scope(val ownerId:String,val deviceId:String,val generation:Long,val enrollmentId:String) {
        init { listOf(ownerId,deviceId,enrollmentId).forEach(::validId);require(generation in 0..9007199254740991L) }
    }
    sealed interface Reply
    data class Terminal(val scope:Scope,val state:String,val spkiSha256:String?=null,val enrollmentState:String?=null):Reply
    data class Ceremony(val token:String,val options:Map<String,Any?>,val expiresAt:Long):Reply
    fun parse(status:Int,bytes:ByteArray,step:String,scope:Scope):Reply {
        require(step in setOf("enroll-final-state","enroll-cancel-begin","enroll-cancel-finish"))
        // Even a well-formed terminal body at any other status is non-authoritative.
        require(status==200)
        val body=EnrollmentJson.decode(bytes);require(body.keys==setOf("ok","result")&&body["ok"]==true)
        val result=map(body["result"])
        if(step!="enroll-cancel-begin")return terminal(result,scope)
        if(result.keys==setOf("terminal"))return terminal(map(result["terminal"]),scope)
        require(result.keys==setOf("token","options","expiresAt"))
        val token=result["token"] as? String?:error("token");require(token.length in 1..4096&&token.all{it.code in 0x21..0x7e})
        val options=map(result["options"])
        require(options.keys==setOf("rpId","challenge","allowCredentials","timeout","userVerification"))
        require(options["rpId"]=="otpanda.github.io"&&options["userVerification"]=="required")
        val challenge=options["challenge"] as? String?:error("challenge");require(challenge.matches(Regex("[A-Za-z0-9_-]{43}")))
        val timeout=integer(options["timeout"]);require(timeout in 1..120000)
        val allowed=options["allowCredentials"] as? List<*>?:error("credentials");require(allowed.size<=1000)
        for(value in allowed){val c=map(value);require(c.keys==setOf("id","type")||c.keys==setOf("id","type","transports"));require(c["type"]=="public-key");val id=c["id"] as? String?:error("credential");require(id.matches(Regex("[A-Za-z0-9_-]{2,1366}")));if(c.containsKey("transports")){val transports=c["transports"] as? List<*>?:error("transports");require(transports.all{it in setOf("ble","cable","hybrid","internal","nfc","smart-card","usb")})}}
        return Ceremony(token,options,integer(result["expiresAt"]))
    }
    private fun terminal(r:Map<String,Any?>,scope:Scope):Terminal {
        val base=setOf("version","enrollmentId","ownerId","deviceId","generation","state")
        val state=r["state"] as? String?:error("state")
        require(state in setOf("closed","committed"))
        require(r.keys==if(state=="closed")base else base+setOf("spkiSha256","enrollmentState"))
        require(integer(r["version"])==2L)
        require(r["enrollmentId"]==scope.enrollmentId&&r["ownerId"]==scope.ownerId&&r["deviceId"]==scope.deviceId&&integer(r["generation"])==scope.generation)
        if(state=="closed")return Terminal(scope,state)
        val hash=r["spkiSha256"] as? String?:error("hash");require(hash.matches(Regex("[0-9a-f]{64}")))
        val enrollmentState=r["enrollmentState"] as? String?:error("enrollment state");require(enrollmentState in setOf("active","held"))
        return Terminal(scope,state,hash,enrollmentState)
    }
    private fun integer(v:Any?):Long {require(v is Long||v is Int);return (v as Number).toLong().also{require(it in 0..9007199254740991L)}}
    @Suppress("UNCHECKED_CAST") private fun map(v:Any?):Map<String,Any?> {require(v is Map<*,*>&&v.keys.all{it is String});return v as Map<String,Any?>}
}
