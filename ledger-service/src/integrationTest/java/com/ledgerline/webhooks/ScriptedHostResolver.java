package com.ledgerline.webhooks;

import com.ledgerline.webhooks.application.HostResolver;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/** Answers scripted host names with fixed addresses and resolves every other name normally. */
public class ScriptedHostResolver implements HostResolver {

  private final Map<String, List<InetAddress>> answers = new ConcurrentHashMap<>();

  public void answer(String host, String... addresses) {
    try {
      InetAddress[] resolved = new InetAddress[addresses.length];
      for (int i = 0; i < addresses.length; i++) {
        resolved[i] = InetAddress.getByName(addresses[i]);
      }
      answers.put(host, List.of(resolved));
    } catch (UnknownHostException e) {
      throw new IllegalArgumentException(e);
    }
  }

  public void forget(String host) {
    answers.remove(host);
  }

  @Override
  public List<InetAddress> resolve(String host) throws UnknownHostException {
    List<InetAddress> scripted = answers.get(host);
    return scripted != null ? scripted : HostResolver.system().resolve(host);
  }
}
