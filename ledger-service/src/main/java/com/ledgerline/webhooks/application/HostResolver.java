package com.ledgerline.webhooks.application;

import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.List;

/** Resolves a host name, or parses an address literal, into network addresses. */
public interface HostResolver {

  List<InetAddress> resolve(String host) throws UnknownHostException;

  /** The operating system resolver. */
  static HostResolver system() {
    return host -> List.of(InetAddress.getAllByName(host));
  }
}
