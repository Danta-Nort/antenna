-- SPDX-License-Identifier: AGPL-3.0-only
-- The database of a phone build with contacts and closeness (schema 21, D-171, D-174) and no group tables: its
-- sqlite_master as that build's own migrations leave a new file. Fixture of store_upgrade_tests.rs.
CREATE TABLE meta(key TEXT PRIMARY KEY, value BLOB NOT NULL);
CREATE TABLE contacts(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  label TEXT NOT NULL UNIQUE,
  trust INTEGER NOT NULL CHECK (trust BETWEEN 1 AND 5),
  created_ms INTEGER NOT NULL
, closeness TEXT NOT NULL DEFAULT 'normal');
CREATE TABLE links(
  link_id BLOB PRIMARY KEY,
  contact_id INTEGER NOT NULL REFERENCES contacts(id),
  role TEXT NOT NULL,
  net_mode TEXT NOT NULL,
  state TEXT NOT NULL,
  created_ms INTEGER NOT NULL,
  transcript_hash BLOB NOT NULL,
  pairing_kx TEXT NOT NULL,
  local_secret BLOB NOT NULL,
  local_port INTEGER,
  peer_endpoint BLOB NOT NULL,
  peer_addrs BLOB NOT NULL,
  root_ed25519_seed BLOB NOT NULL,
  root_ed25519_pk BLOB NOT NULL,
  root_mldsa_seed BLOB NOT NULL,
  root_mldsa_vk BLOB NOT NULL,
  peer_root_ed25519 BLOB NOT NULL,
  peer_root_mldsa BLOB NOT NULL,
  sig_local_addr TEXT NOT NULL,
  sig_remote_addr TEXT NOT NULL,
  lamport INTEGER NOT NULL DEFAULT 0,
  last_kx TEXT,
  last_rx_version INTEGER,
  last_rx_pq_len INTEGER,
  last_paths TEXT,
  state_counter INTEGER NOT NULL DEFAULT 0,
  blocked TEXT,
  hist_note TEXT,
  verified_ms INTEGER,
  rekey_pending BLOB
, peer_features TEXT, pair_version INTEGER NOT NULL DEFAULT 1, via TEXT NOT NULL DEFAULT 'code', key_verified INTEGER NOT NULL DEFAULT 1, contact_state TEXT NOT NULL DEFAULT 'active', accept_trust INTEGER, req_name TEXT, req_username TEXT, peer_wake INTEGER NOT NULL DEFAULT 0, peer_wake_n INTEGER NOT NULL DEFAULT 0, wake_told INTEGER);
CREATE TABLE sig_identity(
  link_id BLOB PRIMARY KEY REFERENCES links(link_id),
  keypair BLOB NOT NULL,
  registration_id INTEGER NOT NULL
);
CREATE TABLE sig_remote_identity(
  link_id BLOB NOT NULL REFERENCES links(link_id),
  address TEXT NOT NULL,
  identity BLOB NOT NULL,
  PRIMARY KEY(link_id, address)
);
CREATE TABLE sig_session(
  link_id BLOB NOT NULL REFERENCES links(link_id),
  address TEXT NOT NULL,
  record BLOB NOT NULL,
  PRIMARY KEY(link_id, address)
);
CREATE TABLE messages(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  id BLOB NOT NULL UNIQUE,
  link_id BLOB NOT NULL REFERENCES links(link_id),
  direction TEXT NOT NULL,
  author BLOB NOT NULL,
  lamport INTEGER NOT NULL,
  ts INTEGER NOT NULL,
  kind TEXT NOT NULL,
  body TEXT NOT NULL,
  core BLOB NOT NULL,
  received_ms INTEGER NOT NULL,
  read INTEGER NOT NULL DEFAULT 0,
  failed INTEGER NOT NULL DEFAULT 0,
  n INTEGER NOT NULL DEFAULT 0,
  sig BLOB,
  origin TEXT NOT NULL DEFAULT 'live'
, agent TEXT, agent_key BLOB, to_kind TEXT, to_agent TEXT, topic_id BLOB, topic_title TEXT, undelivered TEXT, urgent INTEGER NOT NULL DEFAULT 0, hidden INTEGER NOT NULL DEFAULT 0);
CREATE INDEX messages_unread ON messages(direction, read);
CREATE TABLE message_parents(
  link_id BLOB NOT NULL,
  msg_id BLOB NOT NULL,
  parent_id BLOB NOT NULL,
  PRIMARY KEY(msg_id, parent_id)
);
CREATE INDEX message_parents_by_parent ON message_parents(link_id, parent_id);
CREATE TABLE heads(
  link_id BLOB NOT NULL,
  msg_id BLOB NOT NULL,
  PRIMARY KEY(link_id, msg_id)
);
CREATE TABLE outbox(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  link_id BLOB NOT NULL REFERENCES links(link_id),
  msg_id BLOB NOT NULL,
  blob BLOB NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  created_ms INTEGER NOT NULL
, mbx_epoch INTEGER);
CREATE TABLE agents(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL UNIQUE,
  token_hash BLOB NOT NULL UNIQUE,
  links TEXT,
  local_level INTEGER NOT NULL DEFAULT 0 CHECK (local_level BETWEEN 0 AND 5),
  created_ms INTEGER NOT NULL,
  start_seq INTEGER NOT NULL DEFAULT 0,
  session_started_ms INTEGER NOT NULL,
  anchor_pid INTEGER,
  anchor_start INTEGER,
  anchor_comm TEXT,
  taint TEXT NOT NULL DEFAULT '[]',
  declared TEXT NOT NULL DEFAULT '[]'
, anchor_boot TEXT, everyone INTEGER NOT NULL DEFAULT 1, tasks_from TEXT);
CREATE TABLE agent_cursor(
  agent_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  link_id BLOB NOT NULL,
  last_seq INTEGER NOT NULL, reply_to BLOB,
  PRIMARY KEY(agent_id, link_id)
);
CREATE TABLE receipts(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  link_id BLOB NOT NULL REFERENCES links(link_id),
  ts INTEGER NOT NULL,
  actor TEXT NOT NULL,
  action TEXT NOT NULL,
  decision TEXT NOT NULL,
  reason TEXT NOT NULL DEFAULT '',
  msg_id BLOB,
  approval_id TEXT
);
CREATE INDEX receipts_by_link ON receipts(link_id, seq);
CREATE TABLE link_agents(
  link_id BLOB NOT NULL,
  side TEXT NOT NULL CHECK (side IN ('me', 'peer')),
  key BLOB NOT NULL,
  name TEXT NOT NULL,
  seed BLOB,
  announced_n INTEGER NOT NULL,
  announced_ms INTEGER NOT NULL,
  revoked_n INTEGER,
  PRIMARY KEY(link_id, key)
);
CREATE TABLE wake_rules(
  link_id BLOB PRIMARY KEY REFERENCES links(link_id) ON DELETE CASCADE,
  agent_id INTEGER NOT NULL,
  rule TEXT NOT NULL,
  created_ms INTEGER NOT NULL
);
CREATE TABLE local_models(
  id TEXT PRIMARY KEY,
  state TEXT NOT NULL,
  size INTEGER NOT NULL,
  sha256 TEXT NOT NULL,
  verified TEXT,
  added_ms INTEGER NOT NULL
);
CREATE TABLE local_agents(
  agent_id INTEGER PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
  model TEXT NOT NULL,
  created_ms INTEGER NOT NULL
);
CREATE TABLE local_turns(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  agent_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  counterpart TEXT NOT NULL,
  turn INTEGER NOT NULL,
  role TEXT NOT NULL CHECK (role IN ('owner', 'agent')),
  text TEXT NOT NULL,
  ts INTEGER NOT NULL,
  outcome TEXT,
  detail TEXT,
  usage TEXT
);
CREATE INDEX local_turns_by_agent ON local_turns(agent_id, counterpart, seq);
CREATE TABLE teams(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL UNIQUE,
  project TEXT NOT NULL,
  git_dir TEXT NOT NULL,
  lead_id INTEGER REFERENCES agents(id) ON DELETE SET NULL,
  target TEXT NOT NULL,
  integration TEXT NOT NULL,
  cfg TEXT NOT NULL,
  state TEXT NOT NULL,
  apply_request TEXT,
  created_ms INTEGER NOT NULL
);
CREATE TABLE team_members(
  agent_id INTEGER PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
  team_id INTEGER NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
  role TEXT NOT NULL,
  kind TEXT NOT NULL,
  spec TEXT NOT NULL,
  spawned_by TEXT NOT NULL,
  state TEXT NOT NULL,
  created_ms INTEGER NOT NULL
);
CREATE TABLE team_tasks(
  id TEXT PRIMARY KEY,
  team_id INTEGER NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
  state TEXT NOT NULL,
  assignee INTEGER,
  rec TEXT NOT NULL,
  created_ms INTEGER NOT NULL,
  updated_ms INTEGER NOT NULL
);
CREATE INDEX team_tasks_by_team ON team_tasks(team_id, created_ms);
CREATE TABLE team_log(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  team_id INTEGER NOT NULL REFERENCES teams(id) ON DELETE CASCADE,
  ts INTEGER NOT NULL,
  actor TEXT NOT NULL,
  action TEXT NOT NULL,
  task TEXT,
  decision TEXT NOT NULL,
  detail TEXT NOT NULL DEFAULT ''
);
CREATE TABLE agent_counterparts(
  agent_id INTEGER PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
  link_id BLOB NOT NULL REFERENCES links(link_id),
  agent TEXT,
  created_ms INTEGER NOT NULL
);
CREATE TABLE chats(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  agent TEXT NOT NULL,
  name TEXT,
  notify TEXT CHECK (notify IN ('all', 'asks', 'off')),
  archived_ms INTEGER,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, agent)
);
CREATE TABLE own_pictures(
  subject TEXT PRIMARY KEY,
  drawn TEXT,
  photo BLOB,
  updated_ms INTEGER NOT NULL
);
CREATE TABLE peer_pictures(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  subject TEXT NOT NULL,
  n INTEGER NOT NULL,
  drawn TEXT,
  photo BLOB,
  photo_mime TEXT,
  shown BLOB,
  state TEXT CHECK (state IN ('unchecked', 'ok', 'refused')),
  updated_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, subject)
);
CREATE TABLE peer_media(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  file_id BLOB NOT NULL,
  n INTEGER NOT NULL,
  width INTEGER NOT NULL,
  height INTEGER NOT NULL,
  duration_ms INTEGER,
  poster BLOB,
  shown BLOB,
  state TEXT CHECK (state IN ('unchecked', 'ok', 'refused')),
  updated_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, file_id)
);
CREATE TABLE agent_escalation(
  agent_id INTEGER PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE
);
CREATE TABLE escalations(
  id TEXT PRIMARY KEY,
  agent_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  link_id BLOB,
  question TEXT NOT NULL,
  read_from TEXT NOT NULL DEFAULT '[]',
  state TEXT NOT NULL CHECK (state IN ('open', 'answered', 'dismissed', 'sent')),
  answer TEXT,
  created_ms INTEGER NOT NULL,
  answered_ms INTEGER,
  message_id TEXT,
  delivered INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE resident_park(
  link_id BLOB PRIMARY KEY REFERENCES links(link_id) ON DELETE CASCADE,
  data BLOB NOT NULL,
  files INTEGER NOT NULL,
  bytes INTEGER NOT NULL,
  parked_ms INTEGER NOT NULL
);
CREATE TABLE approvers(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  agent_id INTEGER UNIQUE REFERENCES agents(id) ON DELETE CASCADE,
  link_id BLOB REFERENCES links(link_id) ON DELETE CASCADE,
  peer_agent TEXT,
  peer_key BLOB,
  agents TEXT,
  kinds TEXT,
  created_ms INTEGER NOT NULL,
  CHECK ((agent_id IS NOT NULL AND link_id IS NULL)
    OR (agent_id IS NULL AND link_id IS NOT NULL AND peer_agent IS NOT NULL AND peer_key IS NOT NULL)),
  UNIQUE(link_id, peer_agent)
);
CREATE TABLE delegated_answers(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  approval_id TEXT NOT NULL,
  action TEXT NOT NULL,
  requester TEXT NOT NULL,
  contact TEXT NOT NULL,
  target TEXT,
  approver TEXT NOT NULL,
  device TEXT,
  decision TEXT NOT NULL CHECK (decision IN ('approved', 'denied', 'refused')),
  reason TEXT NOT NULL,
  why TEXT,
  summary TEXT NOT NULL,
  at_ms INTEGER NOT NULL
);
CREATE TABLE file_allow(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  entry TEXT NOT NULL,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, entry)
);
CREATE TABLE file_save_dirs(
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  agent TEXT NOT NULL,
  path TEXT NOT NULL,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY(link_id, agent)
);
CREATE TABLE local_routes(
  a_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  b_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  a_tasks INTEGER NOT NULL DEFAULT 0,
  b_tasks INTEGER NOT NULL DEFAULT 0,
  created_ms INTEGER NOT NULL,
  PRIMARY KEY (a_id, b_id),
  CHECK (a_id < b_id)
);
CREATE TABLE agent_local_counterparts(
  agent_id INTEGER PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
  peer_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  created_ms INTEGER NOT NULL
);
CREATE TABLE local_messages(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  id TEXT NOT NULL UNIQUE,
  from_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  to_id INTEGER NOT NULL REFERENCES agents(id) ON DELETE CASCADE,
  text TEXT NOT NULL,
  carried TEXT NOT NULL,
  local_level INTEGER NOT NULL,
  hop INTEGER NOT NULL,
  created_ms INTEGER NOT NULL,
  read_ms INTEGER
);
CREATE TABLE mbx_epochs(
  link_id BLOB NOT NULL,
  epoch INTEGER NOT NULL,
  bs BLOB,
  created_ms INTEGER NOT NULL,
  announced INTEGER NOT NULL DEFAULT 0,
  got INTEGER NOT NULL DEFAULT 0,
  grace_until INTEGER NOT NULL DEFAULT 0,
  cause TEXT NOT NULL,
  PRIMARY KEY(link_id, epoch)
);
CREATE TABLE mbx_boxes(
  link_id BLOB NOT NULL,
  epoch INTEGER NOT NULL,
  i INTEGER NOT NULL,
  url TEXT NOT NULL,
  after INTEGER NOT NULL DEFAULT 0,
  gone INTEGER NOT NULL DEFAULT 0, push_exp INTEGER,
  PRIMARY KEY(link_id, epoch, i)
);
CREATE TABLE mbx_peer(
  link_id BLOB PRIMARY KEY,
  epoch INTEGER NOT NULL,
  seed BLOB,
  servers TEXT NOT NULL,
  grace_until INTEGER NOT NULL,
  n INTEGER NOT NULL,
  day INTEGER NOT NULL,
  day_count INTEGER NOT NULL
);
CREATE TABLE invites(
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  trust INTEGER NOT NULL,
  label TEXT,
  ek BLOB NOT NULL,
  secret BLOB NOT NULL,
  created_ms INTEGER NOT NULL,
  expires_ms INTEGER NOT NULL
);
CREATE TABLE pending_joins(
  id TEXT PRIMARY KEY,
  link TEXT NOT NULL,
  trust INTEGER NOT NULL,
  label TEXT NOT NULL,
  name TEXT NOT NULL DEFAULT '',
  scanned INTEGER NOT NULL,
  username TEXT,
  created_ms INTEGER NOT NULL,
  next_ms INTEGER NOT NULL,
  backoff_ms INTEGER NOT NULL,
  expires_ms INTEGER NOT NULL
);
CREATE TABLE waiting_messages(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  join_id TEXT,
  link_id BLOB,
  text TEXT NOT NULL,
  created_ms INTEGER NOT NULL
);
CREATE TABLE username(
  id INTEGER PRIMARY KEY CHECK (id = 1),
  shown TEXT NOT NULL,
  name TEXT NOT NULL,
  state TEXT NOT NULL,
  ek BLOB NOT NULL,
  secret BLOB NOT NULL,
  seq INTEGER NOT NULL,
  held_until_ms INTEGER
);
CREATE TABLE blocked_names(
  name TEXT PRIMARY KEY,
  created_ms INTEGER NOT NULL
);
CREATE TABLE contact_due(
  link_id BLOB PRIMARY KEY,
  frame BLOB NOT NULL
);
CREATE TABLE wakes(
  msg_id BLOB PRIMARY KEY,
  link_id BLOB NOT NULL REFERENCES links(link_id) ON DELETE CASCADE,
  incoming INTEGER NOT NULL,
  kind TEXT NOT NULL,
  ref BLOB,
  ts INTEGER NOT NULL,
  at_ms INTEGER NOT NULL,
  rang INTEGER NOT NULL DEFAULT 0,
  answer TEXT,
  answered_ms INTEGER
);
CREATE INDEX wakes_by_link ON wakes(link_id, incoming, at_ms);
CREATE UNIQUE INDEX messages_author_n ON messages(link_id, author, n) WHERE n > 0;
CREATE INDEX messages_link_kind ON messages(link_id, kind, seq);
CREATE INDEX messages_audit ON messages(link_id, author, n, seq);
CREATE INDEX messages_topic ON messages(link_id, topic_id, seq) WHERE topic_id IS NOT NULL;
CREATE INDEX local_messages_to ON local_messages(to_id, read_ms, seq);
INSERT INTO meta(key, value) VALUES ('schema_version', 21);
