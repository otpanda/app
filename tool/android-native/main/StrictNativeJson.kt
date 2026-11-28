package app.otpanda

/** Small strict JSON validator, before Android JSONObject's coercive/lenient
 * parser. Duplicate keys, trailing content, malformed escapes, lone surrogates,
 * non-JSON numbers and nonstandard object syntax all refused. Bounded by reader. */
internal class StrictNativeJson(private val text:String) {
    private var i=0
    private fun ws(){while(i<text.length&&text[i] in " \t\r\n")i++}
    private fun take(c:Char){ws();require(i<text.length&&text[i++]==c)}
    private fun string():String {
        take('"');val b=StringBuilder()
        while(i<text.length){val c=text[i++];if(c=='"'){val s=b.toString();var k=0;while(k<s.length){val v=s[k];if(v.isHighSurrogate()){require(k+1<s.length&&s[k+1].isLowSurrogate());k++}else require(!v.isLowSurrogate());k++};return s}
            require(c>=' ')
            if(c!='\\'){b.append(c);continue}
            require(i<text.length);when(val e=text[i++]){
                '"','\\','/'->b.append(e);'b'->b.append('\b');'f'->b.append('\u000c');'n'->b.append('\n');'r'->b.append('\r');'t'->b.append('\t')
                'u'->{require(i+4<=text.length);val n=text.substring(i,i+4);require(n.all{it in '0'..'9'||it in 'a'..'f'||it in 'A'..'F'});b.append(n.toInt(16).toChar());i+=4}
                else->throw IllegalArgumentException("JSON escape")
            }
        };throw IllegalArgumentException("JSON string")
    }
    private fun value(depth:Int){require(depth<16);ws();require(i<text.length);when(text[i]){
        '{'->{take('{');ws();val keys=mutableSetOf<String>();if(i<text.length&&text[i]=='}'){i++;return};while(true){val key=string();require(keys.add(key));take(':');value(depth+1);ws();require(i<text.length);if(text[i]=='}'){i++;break};take(',')}}
        '['->{take('[');ws();if(i<text.length&&text[i]==']'){i++;return};while(true){value(depth+1);ws();require(i<text.length);if(text[i]==']'){i++;break};take(',')}}
        '"'->string()
        't'->literal("true");'f'->literal("false");'n'->literal("null")
        else->{val m=Regex("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?").find(text,i);require(m!=null&&m.range.first==i);i=m.range.last+1}
    }}
    private fun literal(s:String){require(text.startsWith(s,i));i+=s.length}
    fun validate(){value(0);ws();require(i==text.length)}
}
