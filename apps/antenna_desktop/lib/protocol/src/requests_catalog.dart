// SPDX-License-Identifier: AGPL-3.0-only
// The agent catalog (CONTROL §48, D-205; experimental): an owner command, never an agent's. A part of requests.dart.

part of 'requests.dart';

/// `agent_catalog`: the agents the node's directory offers, by category. Reply: `agent_catalog` ([AgentCatalog]
/// through `XDaemon.agentCatalog`).
final class AgentCatalogRequest extends ContactFlowRequest {
  const AgentCatalogRequest();
  @override
  String get cmd => 'agent_catalog';
  @override
  Json get fields => const {};
}
