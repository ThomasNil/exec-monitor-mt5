//+------------------------------------------------------------------+
//|                                           ExecMonitorUpload.mqh |
//|  Uploads queued rows from ExecMonitor.mqh's local SQLite database |
//|  to the FyrAlgo ingest backend (fyralgo-ingest, api.fyralgo.com). |
//|                                                                  |
//|  #include ExecMonitor.mqh before this file -- it reuses that      |
//|  module's open database handle (g_em_db) and EM_SqlEscape()      |
//|  rather than opening a second connection to the same file.       |
//|                                                                  |
//|  Requires the backend URL to be added under Tools > Options >    |
//|  Expert Advisors > "Allow WebRequest for listed URL" -- without   |
//|  that, every request fails with error 4014 (printed once, with   |
//|  instructions, not spammed every retry).                          |
//|                                                                  |
//|  Design (see fyralgo-ingest/docs/DESIGN.md for the server side):  |
//|    - install_id is generated once and persisted locally (table   |
//|      `client_config` in the same exec_monitor.sqlite), so a      |
//|      restart never re-registers or gets issued a new api_key.    |
//|    - account_hash is computed HERE, client-side, as               |
//|      sha256(server|login) -- the raw login is never transmitted; |
//|      the server applies its own pepper on top before storing it. |
//|    - comment/magic are deliberately never uploaded (kept          |
//|      local-only), matching the project's stated privacy stance.  |
//|    - A row is marked uploaded=1 only after a 200 response naming  |
//|      it accepted; anything else (network error, non-200, 401)    |
//|      leaves it queued for the next timer tick -- no data is ever  |
//|      dropped on a failed send.                                   |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

//--- sharing status, surfaced by both dashboards so the user can see at a glance whether their
//--- data is actually reaching the backend. Without this, a missing WebRequest whitelist fails
//--- silently: the queue just grows and nothing ever tells the trader.
#define EM_UP_DISABLED 0   // InpUploadEnabled = false
#define EM_UP_PENDING  1   // enabled, not registered yet
#define EM_UP_OK       2   // last upload succeeded
#define EM_UP_BLOCKED  3   // WebRequest not whitelisted (error 4014)
#define EM_UP_ERROR    4   // network / server error

//--- module state
string   g_em_upload_backend_url      = "";
string   g_em_upload_install_id       = "";
string   g_em_upload_api_key          = "";
int      g_em_upload_batch_size       = 50;
int      g_em_upload_interval_sec     = 45;
datetime g_em_upload_last_attempt     = 0;
bool     g_em_upload_whitelist_warned = false;
int      g_em_upload_state            = EM_UP_DISABLED;
datetime g_em_upload_last_ok          = 0;
int      g_em_upload_queue            = 0;

//+------------------------------------------------------------------+
//| Internal: escape a string for embedding in a JSON string literal  |
//+------------------------------------------------------------------+
string EM_Upload_JsonEscape(const string s)
  {
   string out = s;
   StringReplace(out, "\\", "\\\\"); // must run first, or the escapes below get double-escaped
   StringReplace(out, "\"", "\\\"");
   StringReplace(out, "\n", "\\n");
   StringReplace(out, "\r", "\\r");
   StringReplace(out, "\t", "\\t");
   return out;
  }

//+------------------------------------------------------------------+
//| Internal: convert MT5's dot-separated date ("YYYY.MM.DD HH:MM:SS")|
//| to ISO ("YYYY-MM-DD HH:MM:SS"). Postgres's default timestamp      |
//| parser does not reliably accept the dot form, so the server-side  |
//| insert would fail on every batch without this conversion.         |
//+------------------------------------------------------------------+
string EM_Upload_IsoTime(const string mt5_time)
  {
   string result = mt5_time;
   if(StringLen(result) >= 8)
     {
      StringSetCharacter(result, 4, '-');
      StringSetCharacter(result, 7, '-');
     }
   return result;
  }

//+------------------------------------------------------------------+
//| Internal: current UTC time as a proper ISO 8601 string             |
//+------------------------------------------------------------------+
string EM_Upload_Iso8601Now()
  {
   MqlDateTime dt;
   TimeToStruct(TimeGMT(), dt);
   return StringFormat("%04d-%02d-%02dT%02d:%02d:%02dZ", dt.year, dt.mon, dt.day, dt.hour, dt.min, dt.sec);
  }

//+------------------------------------------------------------------+
//| Internal: n random lowercase hex characters                       |
//+------------------------------------------------------------------+
string EM_Upload_RandomHex(const int n)
  {
   string hex = "0123456789abcdef";
   string s = "";
   for(int i = 0; i < n; i++)
      s += StringSubstr(hex, MathRand() % 16, 1);
   return s;
  }

//+------------------------------------------------------------------+
//| Internal: a UUID-v4-shaped identifier. Not cryptographically      |
//| random -- fine here, it is only an installation label, never a    |
//| secret (unlike account_hash or the api_key).                      |
//+------------------------------------------------------------------+
string EM_Upload_GenerateUuid4()
  {
   string variant_chars = "89ab";
   return EM_Upload_RandomHex(8) + "-" + EM_Upload_RandomHex(4) + "-4" + EM_Upload_RandomHex(3) + "-" +
          StringSubstr(variant_chars, MathRand() % 4, 1) + EM_Upload_RandomHex(3) + "-" + EM_Upload_RandomHex(12);
  }

//+------------------------------------------------------------------+
//| Internal: UTF-8 bytes of a string, with no trailing NUL. Does not |
//| assume whether StringToCharArray appends one (that depends on     |
//| whether an explicit count is passed) -- it checks the actual last |
//| byte and strips it only if it is really there. Getting this wrong |
//| either corrupts outgoing JSON (a trailing NUL) or truncates it    |
//| (stripping a real final character, e.g. the closing '}').         |
//+------------------------------------------------------------------+
void EM_Upload_StringToUtf8Bytes(const string s, uchar &out_bytes[])
  {
   int n = StringToCharArray(s, out_bytes, 0, StringLen(s), CP_UTF8);
   if(n > 0 && out_bytes[n - 1] == 0)
      ArrayResize(out_bytes, n - 1);
   else
      ArrayResize(out_bytes, n);
  }

//+------------------------------------------------------------------+
//| Internal: hex-encoded SHA-256 of a UTF-8 string, via the built-in |
//| CryptEncode hash mode (no external library needed).                |
//+------------------------------------------------------------------+
string EM_Upload_Sha256Hex(const string plaintext)
  {
   uchar data[];
   EM_Upload_StringToUtf8Bytes(plaintext, data);

   uchar key[];   // hash methods take an empty key
   uchar result[];
   int result_len = CryptEncode(CRYPT_HASH_SHA256, data, key, result);
   if(result_len <= 0)
     {
      Print("ExecMonitor: SHA256 hashing failed, error ", GetLastError());
      return "";
     }

   string hex = "";
   for(int i = 0; i < result_len; i++)
      hex += StringFormat("%02x", result[i]);
   return hex;
  }

//+------------------------------------------------------------------+
//| Internal: local persistence for install_id / api_key, stored in   |
//| the same database as the execution rows (table client_config).   |
//+------------------------------------------------------------------+
void EM_Upload_EnsureConfigTable()
  {
   if(g_em_db == INVALID_HANDLE) return;
   DatabaseExecute(g_em_db, "CREATE TABLE IF NOT EXISTS client_config (key TEXT PRIMARY KEY, value TEXT)");
  }

bool EM_Upload_GetConfig(const string key, string &out_value)
  {
   out_value = "";
   if(g_em_db == INVALID_HANDLE) return false;
   int req = DatabasePrepare(g_em_db, StringFormat("SELECT value FROM client_config WHERE key='%s'", EM_SqlEscape(key)));
   if(req == INVALID_HANDLE) return false;
   bool found = false;
   if(DatabaseRead(req))
     {
      DatabaseColumnText(req, 0, out_value);
      found = true;
     }
   DatabaseFinalize(req);
   return found;
  }

void EM_Upload_SetConfig(const string key, const string value)
  {
   if(g_em_db == INVALID_HANDLE) return;
   string sql = StringFormat(
      "INSERT INTO client_config (key,value) VALUES ('%s','%s') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
      EM_SqlEscape(key), EM_SqlEscape(value));
   DatabaseExecute(g_em_db, sql);
  }

//+------------------------------------------------------------------+
//| Internal: register this installation and store the issued key.    |
//| Safe to call repeatedly -- e.g. after a 401 clears the stored key. |
//+------------------------------------------------------------------+
bool EM_Upload_Register()
  {
   string body = StringFormat("{\"install_id\":\"%s\",\"platform\":\"MT5\"}", g_em_upload_install_id);

   uchar data[];
   EM_Upload_StringToUtf8Bytes(body, data);

   uchar  result[];
   string result_headers;
   ResetLastError();
   int status = WebRequest("POST", g_em_upload_backend_url + "/v1/register",
                            "Content-Type: application/json\r\n", 5000, data, result, result_headers);

   if(status == -1)
     {
      int err = GetLastError();
      if(err == 4014)
        {
         g_em_upload_state = EM_UP_BLOCKED;
         if(!g_em_upload_whitelist_warned)
           {
            Print("ExecMonitor: WebRequest blocked -- add '", g_em_upload_backend_url,
                  "' under Tools > Options > Expert Advisors > Allow WebRequest for listed URL.");
            g_em_upload_whitelist_warned = true;
           }
        }
      else
        {
         g_em_upload_state = EM_UP_ERROR;
         Print("ExecMonitor: register request failed, error ", err);
        }
      return false;
     }

   string response = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);
   if(status != 200)
     {
      Print("ExecMonitor: register HTTP ", status, ": ", response);
      return false;
     }

   // Response is the fixed shape {"api_key":"..."} -- extracted directly rather than via a
   // general JSON parser, since the shape is small and known.
   int key_pos = StringFind(response, "\"api_key\"");
   int colon   = (key_pos >= 0) ? StringFind(response, ":", key_pos) : -1;
   int q1      = (colon   >= 0) ? StringFind(response, "\"", colon + 1) : -1;
   int q2      = (q1      >= 0) ? StringFind(response, "\"", q1 + 1) : -1;
   if(q1 < 0 || q2 < 0)
     {
      Print("ExecMonitor: could not parse api_key from register response: ", response);
      return false;
     }

   g_em_upload_api_key = StringSubstr(response, q1 + 1, q2 - q1 - 1);
   EM_Upload_SetConfig("api_key", g_em_upload_api_key);
   Print("ExecMonitor: registered with backend (install_id=", g_em_upload_install_id, ")");
   return true;
  }

//+------------------------------------------------------------------+
//| Internal: build one batch from unsent rows and POST it. Rows are  |
//| only marked uploaded on a confirmed 200 -- any other outcome      |
//| (network error, non-200, 401) leaves them queued for next time.   |
//+------------------------------------------------------------------+
void EM_Upload_SendBatch()
  {
   if(g_em_db == INVALID_HANDLE) return;

   string sql = "SELECT id, deal_ticket, order_ticket, position_id, event_time, deal_time_msc, symbol, "
                "deal_type, entry_type, order_type, volume, requested_price, fill_price, slippage_points, "
                "slippage_money, slippage_valid, execution_ms, exec_metrics_valid, ping_us, "
                "spread_at_fill_points, spread_avg_60s_points, spread_median_60s_points, "
                "spread_min_60s_points, spread_max_60s_points, tick_count_60s, tail_ticks_json, backfilled "
                "FROM executions WHERE uploaded=0 ORDER BY id LIMIT " + IntegerToString(g_em_upload_batch_size);

   int req = DatabasePrepare(g_em_db, sql);
   if(req == INVALID_HANDLE)
     {
      Print("ExecMonitor: upload query failed, error ", GetLastError());
      return;
     }

   string events_json = "";
   long   ids[];
   int    count = 0;

   while(DatabaseRead(req))
     {
      long   id, deal_ticket, order_ticket, position_id, deal_time_msc, execution_ms, ping_us;
      int    slippage_valid_i, exec_valid_i, tick_count, backfilled_i;
      double volume, requested_price, fill_price, slippage_points, slippage_money;
      double spr_fill, spr_avg, spr_med, spr_min, spr_max;
      string event_time, symbol, deal_type, entry_type, order_type, tail_ticks_json;

      DatabaseColumnLong(req, 0, id);
      DatabaseColumnLong(req, 1, deal_ticket);
      DatabaseColumnLong(req, 2, order_ticket);
      DatabaseColumnLong(req, 3, position_id);
      DatabaseColumnText(req, 4, event_time);
      DatabaseColumnLong(req, 5, deal_time_msc);
      DatabaseColumnText(req, 6, symbol);
      DatabaseColumnText(req, 7, deal_type);
      DatabaseColumnText(req, 8, entry_type);
      DatabaseColumnText(req, 9, order_type);
      DatabaseColumnDouble(req, 10, volume);
      DatabaseColumnDouble(req, 11, requested_price);
      DatabaseColumnDouble(req, 12, fill_price);
      DatabaseColumnDouble(req, 13, slippage_points);
      DatabaseColumnDouble(req, 14, slippage_money);
      DatabaseColumnInteger(req, 15, slippage_valid_i);
      DatabaseColumnLong(req, 16, execution_ms);
      DatabaseColumnInteger(req, 17, exec_valid_i);
      DatabaseColumnLong(req, 18, ping_us);
      DatabaseColumnDouble(req, 19, spr_fill);
      DatabaseColumnDouble(req, 20, spr_avg);
      DatabaseColumnDouble(req, 21, spr_med);
      DatabaseColumnDouble(req, 22, spr_min);
      DatabaseColumnDouble(req, 23, spr_max);
      DatabaseColumnInteger(req, 24, tick_count);
      DatabaseColumnText(req, 25, tail_ticks_json);
      DatabaseColumnInteger(req, 26, backfilled_i);

      bool   backfilled = (backfilled_i != 0);
      string source     = backfilled ? "backfill" : "live";
      if(tail_ticks_json == "") tail_ticks_json = "[]";

      string ev = StringFormat(
         "{\"deal_ticket\":%I64d,\"order_ticket\":%I64d,\"position_id\":%I64d,"
         "\"event_time_srv\":\"%s\",\"deal_time_msc\":%I64d,\"symbol\":\"%s\","
         "\"deal_type\":\"%s\",\"entry_type\":\"%s\",\"order_type\":\"%s\",\"volume\":%.4f,"
         "\"requested_price\":%.5f,\"fill_price\":%.5f,\"slippage_points\":%.4f,"
         "\"slippage_money\":%.4f,\"slippage_valid\":%s,\"execution_ms\":%I64d,"
         "\"exec_metrics_valid\":%s,\"ping_us\":%I64d,"
         "\"spread\":{\"at_fill_points\":%.4f,\"avg_60s_points\":%.4f,\"median_60s_points\":%.4f,"
         "\"min_60s_points\":%.4f,\"max_60s_points\":%.4f,\"tick_count_60s\":%d},"
         "\"tail_ticks\":%s,\"source\":\"%s\",\"backfilled\":%s}",
         deal_ticket, order_ticket, position_id,
         EM_Upload_JsonEscape(EM_Upload_IsoTime(event_time)), deal_time_msc, EM_Upload_JsonEscape(symbol),
         EM_Upload_JsonEscape(deal_type), EM_Upload_JsonEscape(entry_type), EM_Upload_JsonEscape(order_type), volume,
         requested_price, fill_price, slippage_points,
         slippage_money, (slippage_valid_i != 0 ? "true" : "false"), execution_ms,
         (exec_valid_i != 0 ? "true" : "false"), ping_us,
         spr_fill, spr_avg, spr_med, spr_min, spr_max, tick_count,
         tail_ticks_json, source, (backfilled ? "true" : "false"));

      events_json += (count > 0 ? "," : "") + ev;
      ArrayResize(ids, count + 1);
      ids[count] = id;
      count++;
     }
   DatabaseFinalize(req);

   if(count == 0) return; // nothing queued

   string account_hash = EM_Upload_Sha256Hex(AccountInfoString(ACCOUNT_SERVER) + "|" +
                                              IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN)));

   string body = StringFormat(
      "{\"schema_version\":1,\"batch_id\":\"%s\",\"sent_at_utc\":\"%s\","
      "\"client\":{\"platform\":\"MT5\",\"terminal_build\":%d,\"ea_version\":\"1.0\",\"install_id\":\"%s\"},"
      "\"account\":{\"account_hash\":\"%s\",\"broker\":\"%s\",\"server\":\"%s\","
      "\"currency\":\"%s\",\"account_type\":\"%s\",\"leverage\":%d},"
      "\"events\":[%s]}",
      EM_Upload_GenerateUuid4(), EM_Upload_Iso8601Now(),
      (int)TerminalInfoInteger(TERMINAL_BUILD), g_em_upload_install_id,
      account_hash, EM_Upload_JsonEscape(AccountInfoString(ACCOUNT_COMPANY)),
      EM_Upload_JsonEscape(AccountInfoString(ACCOUNT_SERVER)),
      AccountInfoString(ACCOUNT_CURRENCY), EM_AccountTypeStr(),
      (int)AccountInfoInteger(ACCOUNT_LEVERAGE), events_json);

   uchar data[];
   EM_Upload_StringToUtf8Bytes(body, data);

   uchar  result[];
   string result_headers;
   string headers = "Content-Type: application/json\r\nAuthorization: Bearer " + g_em_upload_api_key + "\r\n";
   ResetLastError();
   int status = WebRequest("POST", g_em_upload_backend_url + "/v1/executions", headers, 10000, data, result, result_headers);

   if(status == -1)
     {
      int err = GetLastError();
      if(err == 4014)
        {
         g_em_upload_state = EM_UP_BLOCKED;
         if(!g_em_upload_whitelist_warned)
           {
            Print("ExecMonitor: WebRequest blocked -- add '", g_em_upload_backend_url,
                  "' under Tools > Options > Expert Advisors > Allow WebRequest for listed URL.");
            g_em_upload_whitelist_warned = true;
           }
        }
      else
        {
         g_em_upload_state = EM_UP_ERROR;
         Print("ExecMonitor: upload request failed, error ", err);
        }
      return; // rows stay queued, retried next timer tick
     }

   string response = CharArrayToString(result, 0, WHOLE_ARRAY, CP_UTF8);

   if(status == 401)
     {
      // api_key rejected or revoked -- drop it so the next timer tick re-registers.
      g_em_upload_state = EM_UP_PENDING;
      Print("ExecMonitor: upload rejected (401), will re-register: ", response);
      g_em_upload_api_key = "";
      EM_Upload_SetConfig("api_key", "");
      return;
     }

   if(status != 200)
     {
      g_em_upload_state = EM_UP_ERROR;
      Print("ExecMonitor: upload HTTP ", status, ": ", response);
      return; // rows stay queued, retried next timer tick
     }

   string id_list = "";
   for(int i = 0; i < count; i++)
      id_list += (i > 0 ? "," : "") + IntegerToString(ids[i]);
   DatabaseExecute(g_em_db, "UPDATE executions SET uploaded=1 WHERE id IN (" + id_list + ")");

   g_em_upload_state   = EM_UP_OK;
   g_em_upload_last_ok = TimeCurrent();
   Print("ExecMonitor: uploaded ", count, " event(s), server response: ", response);
  }

//+------------------------------------------------------------------+
//| Public: initialize the upload module. Call once from OnInit,      |
//| after EM_Init(). Loads or creates a persistent install_id, and     |
//| loads a previously issued api_key if one is stored.                |
//+------------------------------------------------------------------+
void EM_Upload_Init(const string backend_url, const int batch_size, const int interval_sec)
  {
   g_em_upload_backend_url      = backend_url;
   g_em_upload_batch_size       = batch_size;
   g_em_upload_interval_sec     = interval_sec;
   g_em_upload_last_attempt     = 0;
   g_em_upload_whitelist_warned = false;
   g_em_upload_state            = EM_UP_PENDING;

   EM_Upload_EnsureConfigTable();

   // One-time disclosure, shown once per installation (persisted, so it does not nag on restart).
   // Data sharing is on by default, which is only defensible if the user is actually told -- a
   // silent default is the problem, an informed one is not. The same dialog carries the WebRequest
   // whitelist instruction, since without it nothing can be sent anyway.
   string notice_seen;
   if(!EM_Upload_GetConfig("notice_shown", notice_seen) || notice_seen != "1")
     {
      Alert("ExecMonitor shares anonymised execution quality data (slippage, execution time, ",
            "spread) to build a public broker index. Your broker login is never sent, and your ",
            "P&L is never uploaded at all. To allow it, add ", backend_url,
            " under Tools > Options > Expert Advisors > 'Allow WebRequest for listed URL'. ",
            "To opt out entirely, set InpUploadEnabled = false.");
      EM_Upload_SetConfig("notice_shown", "1");
     }

   string existing_install_id;
   if(!EM_Upload_GetConfig("install_id", existing_install_id) || existing_install_id == "")
     {
      MathSrand((int)TimeLocal() ^ (int)AccountInfoInteger(ACCOUNT_LOGIN) ^ (int)GetTickCount());
      existing_install_id = EM_Upload_GenerateUuid4();
      EM_Upload_SetConfig("install_id", existing_install_id);
     }
   g_em_upload_install_id = existing_install_id;

   string existing_api_key;
   if(EM_Upload_GetConfig("api_key", existing_api_key) && existing_api_key != "")
      g_em_upload_api_key = existing_api_key;
  }

//+------------------------------------------------------------------+
//| Public: call from OnTimer. Throttles itself to interval_sec; does |
//| nothing if EM_Upload_Init was never called (no-op by design, so   |
//| the EA can call this unconditionally).                            |
//+------------------------------------------------------------------+
void EM_Upload_OnTimer()
  {
   if(g_em_upload_backend_url == "") return;
   if(TimeCurrent() - g_em_upload_last_attempt < g_em_upload_interval_sec) return;
   g_em_upload_last_attempt = TimeCurrent();

   // Refresh the pending-queue depth for the dashboards. Cheap, and only once per upload cycle --
   // showing the backlog is what makes an un-whitelisted setup visibly costly rather than silent.
   if(g_em_db != INVALID_HANDLE)
     {
      int req = DatabasePrepare(g_em_db, "SELECT COUNT(*) FROM executions WHERE uploaded=0");
      if(req != INVALID_HANDLE)
        {
         long n = 0;
         if(DatabaseRead(req)) DatabaseColumnLong(req, 0, n);
         DatabaseFinalize(req);
         g_em_upload_queue = (int)n;
        }
     }

   if(g_em_upload_api_key == "")
     {
      EM_Upload_Register(); // next tick will attempt the batch send once this succeeds
      return;
     }

   EM_Upload_SendBatch();
  }

//+------------------------------------------------------------------+
//| Public: sharing status for the dashboards.                        |
//| state is one of the EM_UP_* constants.                            |
//+------------------------------------------------------------------+
void EM_Upload_GetStatus(int &state, int &queue_depth, datetime &last_ok)
  {
   state       = g_em_upload_state;
   queue_depth = g_em_upload_queue;
   last_ok     = g_em_upload_last_ok;
  }

//+------------------------------------------------------------------+
//| Public: short human-readable status line for a panel.             |
//+------------------------------------------------------------------+
string EM_Upload_StatusText()
  {
   switch(g_em_upload_state)
     {
      case EM_UP_DISABLED: return "Sharing off";
      case EM_UP_PENDING:  return "Sharing: connecting...";
      case EM_UP_OK:       return StringFormat("Sharing on · %d queued", g_em_upload_queue);
      case EM_UP_BLOCKED:  return StringFormat("BLOCKED · whitelist URL · %d queued", g_em_upload_queue);
      case EM_UP_ERROR:    return StringFormat("Sharing error · %d queued", g_em_upload_queue);
     }
   return "Sharing: unknown";
  }
