package app.otpanda;
import java.util.*;
import java.nio.charset.StandardCharsets;
public final class RetirementSigningCoreTest {
  static class Docs implements RetirementSigningCore.Store {
    final Map<String,RetirementSigningCore.Identity> rows=new HashMap<>();
    final Set<RetirementSigningCore.Identity> bindings=new HashSet<>();
    boolean corrupt;
    public RetirementSigningCore.Identity retiredForAlias(String a){if(corrupt)throw new IllegalStateException();return rows.get(a);}
    public void retire(RetirementSigningCore.Identity i){rows.put(i.alias(),i);}
    public boolean knownBinding(RetirementSigningCore.Identity i){return bindings.contains(i);}
  }
  static byte[] msg(String endpoint,String device){return ("otpanda-native-v1\nPOST /auth/native/"+endpoint+"\n"+device+"\notpda_"+"A".repeat(55)+"\n123456").getBytes(StandardCharsets.UTF_8);}
  static void deny(Runnable r){try{r.run();throw new AssertionError("expected denial");}catch(SecurityException|IllegalStateException expected){}}
  public static void main(String[] args){
    var d=new Docs();var id=new RetirementSigningCore.Identity("owner","device","old","intent");d.bindings.add(id);
    int[] signed={0};var c=new RetirementSigningCore(d,(a,b)->{signed[0]++;return new byte[]{1};});
    c.sign("old",msg("renew","device"));c.capture(id);c.capture(id);
    deny(()->c.sign("old",msg("renew","device")));
    deny(()->c.sign("old",msg("logout","other")));
    deny(()->c.sign("old",("otpanda-native-v1\nPOST /auth/native/logout\ndevice\nx\n1\n").getBytes(StandardCharsets.UTF_8)));
    c.sign("old",msg("logout","device"));
    deny(()->c.requireMutableAlias("old"));c.requireMutableAlias("new");
    var restarted=new RetirementSigningCore(d,(a,b)->new byte[]{1});
    deny(()->restarted.sign("old",msg("renew","device")));restarted.sign("old",msg("logout","device"));
    var racing=new RetirementSigningCore(d,(a,b)->{d.retire(new RetirementSigningCore.Identity("o","d","race","i"));return new byte[]{1};});
    deny(()->racing.sign("race",msg("renew","d")));
    d.corrupt=true;deny(()->c.sign("old",msg("logout","device")));deny(()->c.requireMutableAlias("new"));
    System.out.println("10 isolated retirement-signing checks PASS; no Android/channel/keystore/durability proof");
  }
}
