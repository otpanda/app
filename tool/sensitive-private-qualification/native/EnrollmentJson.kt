package org.otpanda.sensitive

/** Small strict wire JSON codec. Integers only, duplicate keys rejected, no number
 * coercion through Double, bounded nesting/input. Strings reject unpaired surrogates. */
internal object EnrollmentJson {
    fun encode(value: Any?): String = when(value) {
        null -> "null"
        is Boolean -> value.toString()
        is Int -> value.toString()
        is Long -> value.toString()
        is String -> buildString {
            append('"');var i=0
            while(i<value.length){val c=value[i++];when(c){
                '"'->append("\\\"");'\\'->append("\\\\");'\n'->append("\\n");'\r'->append("\\r");'\t'->append("\\t")
                else->{if(c.code<32)append("\\u%04x".format(c.code)) else {
                    if(c.isHighSurrogate()){require(i<value.length && value[i].isLowSurrogate());append(c);append(value[i++])}
                    else{require(!c.isLowSurrogate());append(c)}
                }}
            }};append('"')
        }
        is Map<*,*> -> {require(value.keys.all{it is String});value.entries.joinToString(",","{","}"){encode(it.key)+":"+encode(it.value)}}
        is List<*> -> value.joinToString(",","[","]"){encode(it)}
        else -> error("unsupported JSON value")
    }
    fun decode(bytes: ByteArray): Map<String, Any?> {
        require(bytes.size<=65536)
        val decoder=Charsets.UTF_8.newDecoder().onMalformedInput(java.nio.charset.CodingErrorAction.REPORT).onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
        val text=decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
        val p=Parser(text);val v=p.value(0);p.space();require(p.at==text.length && v is Map<*,*>)
        @Suppress("UNCHECKED_CAST") return v as Map<String,Any?>
    }
    private class Parser(val s:String){
        var at=0
        fun space(){while(at<s.length && s[at] in " \r\n\t")at++}
        private fun take(c:Char){space();require(at<s.length && s[at++]==c)}
        fun value(depth:Int):Any?{
            require(depth<=16);space();require(at<s.length)
            return when(s[at]){
                '{'->{at++;val m=linkedMapOf<String,Any?>();space();if(at<s.length && s[at]=='}'){at++;m}else{
                    while(true){space();val key=string();require(!m.containsKey(key));take(':');m[key]=value(depth+1);space();require(at<s.length);if(s[at]=='}'){at++;break};take(',')};m}}
                '['->{at++;val a=mutableListOf<Any?>();space();if(at<s.length&&s[at]==']'){at++;a}else{while(true){a.add(value(depth+1));require(a.size<=1000);space();require(at<s.length);if(s[at]==']'){at++;break};take(',')};a}}
                '"'->string()
                't'->{literal("true");true};'f'->{literal("false");false};'n'->{literal("null");null}
                else->{val start=at;if(s[at]=='-')at++;require(at<s.length && s[at] in '0'..'9');if(s[at]=='0')at++ else while(at<s.length&&s[at] in '0'..'9')at++;val n=s.substring(start,at).toLong();require(n in -9007199254740991L..9007199254740991L);n}
            }
        }
        private fun literal(v:String){require(s.startsWith(v,at));at+=v.length}
        private fun string():String{
            take('"');val out=StringBuilder()
            while(true){require(at<s.length);val c=s[at++];if(c=='"')break;require(c.code>=32)
                if(c!='\\')out.append(c) else {require(at<s.length);when(val e=s[at++]){
                    '"','\\','/'->out.append(e);'b'->out.append('\b');'f'->out.append('\u000c');'n'->out.append('\n');'r'->out.append('\r');'t'->out.append('\t')
                    'u'->{require(at+4<=s.length);val h=s.substring(at,at+4);require(h.all{it in "0123456789abcdefABCDEF"});out.append(h.toInt(16).toChar());at+=4}
                    else->error("bad JSON escape")
                }}
            }
            val text=out.toString();var i=0
            while(i<text.length){val c=text[i++];if(c.isHighSurrogate()){require(i<text.length&&text[i++].isLowSurrogate())}else require(!c.isLowSurrogate())}
            return text
        }
    }
}
