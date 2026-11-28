package app.otpanda;

import java.nio.charset.StandardCharsets;
import java.util.Objects;

/** Isolated JVM boundary model. NOT wired to Android channels or real keystore.
 * Every credential operation must use this same serialized instance/lane.
 * Store must be durable, native-owned and outside erased workspace namespaces.
 * Existing bearer tokens and signatures released before retirement remain remote authority.
 */
public final class RetirementSigningCore {
  public record Identity(String owner, String device, String alias, String intent) {
    public Identity { Objects.requireNonNull(owner); Objects.requireNonNull(device); Objects.requireNonNull(alias); Objects.requireNonNull(intent); }
  }
  public interface Store {
    Identity retiredForAlias(String alias); // unreadable throws, never absence
    void retire(Identity exact); // atomic durable insert; conflict throws
    boolean knownBinding(Identity exact); // authenticated native ledger, not caller assertions
  }
  public interface Signer { byte[] sign(String alias, byte[] message); }
  private final Store store;
  private final Signer signer;
  public RetirementSigningCore(Store store, Signer signer) { this.store=store; this.signer=signer; }

  public synchronized void capture(Identity exact) {
    if(!store.knownBinding(exact)) throw new SecurityException("Unknown binding");
    var prior=store.retiredForAlias(exact.alias());
    if(prior!=null&&!prior.equals(exact)) throw new SecurityException("Retired identity conflict");
    store.retire(exact); // must persist before returning; nothing invokes network here
  }

  public synchronized byte[] sign(String alias, byte[] supplied) {
    final byte[] message=supplied.clone();
    final var before=store.retiredForAlias(alias);
    if(before!=null&&!isLogoutFor(message,before.device())) throw new SecurityException("Retired credential");
    final var signature=signer.sign(alias,message);
    // Re-read even on serialized lane: external-process store changes must not
    // release a signature for a newly retired alias. Store cannot remove retirement.
    final var after=store.retiredForAlias(alias);
    if(!Objects.equals(before,after)) throw new SecurityException("Retired during signing");
    return signature;
  }

  /** For ensure/begin/commit/delete/writeDeviceId: may not overwrite a retired
   * alias or rebind its device. New sign-in must allocate a distinct namespace.
   * Real host must call inside the SAME transaction/lane as the mutation. */
  public synchronized void requireMutableAlias(String alias) {
    if(store.retiredForAlias(alias)!=null) throw new SecurityException("Retired alias immutable");
  }

  private static boolean isLogoutFor(byte[] message,String device) {
    final String s=new String(message,StandardCharsets.UTF_8);
    if(!java.util.Arrays.equals(s.getBytes(StandardCharsets.UTF_8),message))return false;
    final String[] p=s.split("\n",-1);
    if(p.length!=5||!p[0].equals("otpanda-native-v1")||!p[1].equals("POST /auth/native/logout")||!p[2].equals(device))return false;
    // Same token syntax must be checked by final adapter against API digest parser.
    // Strict no whitespace/control; server still validates nonce, expiry and signature.
    return p[3].matches("otpda_[A-Za-z0-9_-]{55}")&&p[4].matches("[0-9]{1,16}");
  }
}
