//+------------------------------------------------------------------+
//|                                                  ExecMonitor.mqh |
//|  Measures real execution quality on the account: slippage,       |
//|  execution time, spread at fill, and terminal-to-server ping     |
//|  for every deal that lands on the account (not just this EA's).  |
//|                                                                  |
//|  Storage: Common\Files\FyrAlgo\exec_monitor.sqlite (one table    |
//|  "executions", one row per deal). Local only for now -- no       |
//|  network upload in this phase.                                   |
//|                                                                  |
//|  EA integration:                                                 |
//|    OnInit             -> EM_Init(...)                            |
//|    OnDeinit           -> EM_Deinit()                             |
//|    OnTick             -> EM_OnTick()                             |
//|    OnTimer            -> EM_OnTimer()                            |
//|    OnTradeTransaction -> EM_OnTradeTransaction(trans)             |
//|                                                                  |
//|  Resolution caveat: the EA's own chart symbol gets true tick-by- |
//|  tick sampling via OnTick. Every other active symbol is sampled  |
//|  by polling SymbolInfoTick() on a millisecond timer, so its tick |
//|  history is a downsampled approximation, not every real tick.    |
//|  Good enough for spread context; not a substitute for a live     |
//|  feed on that symbol.                                            |
//|                                                                  |
//|  Slippage sign convention: positive = worse than requested       |
//|  (unfavorable to the trader), negative = price improvement.      |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

#define EM_DB_PATH "FyrAlgo\\exec_monitor.sqlite"

//+------------------------------------------------------------------+
//| One completed execution (deal) record                            |
//+------------------------------------------------------------------+
struct EMExecEvent
  {
   datetime          event_time;
   string            symbol;
   ulong             deal_ticket;
   ulong             order_ticket;
   long              position_id;
   string            deal_type;             // "BUY" / "SELL"
   string            entry_type;             // EnumToString(ENUM_DEAL_ENTRY)
   double            volume;
   long              magic;
   string            comment;
   double            requested_price;
   double            fill_price;
   double            slippage_points;
   double            slippage_money;
   bool              slippage_valid;         // false if requested_price was unusable (e.g. ORDER_PRICE_OPEN = 0)
   bool              order_data_ok;          // false if the originating order could not be read
   long              setup_time_msc;
   long              deal_time_msc;
   long              execution_ms;
   long              ping_us;
   double            spread_at_fill_points;
   double            spread_avg_60s_points;
   double            spread_min_60s_points;
   double            spread_max_60s_points;
   int               tick_count_60s;
   string            order_type;
   bool              exec_metrics_valid;
   bool              has_spread_context;
   double            spread_median_60s_points;
   string            tail_ticks_json;
   bool              backfilled;              // true = reconstructed from history, no live ping/spread
  };

//+------------------------------------------------------------------+
//| Running session aggregates, cheap O(1) reads for a dashboard      |
//+------------------------------------------------------------------+
struct EMAggregateStats
  {
   int               trade_count;            // all logged deals
   int               timed_count;            // deals with valid order data (slippage/exec time)
   double            avg_slippage_points;
   double            avg_slippage_money;
   double            avg_execution_ms;
   double            avg_spread_at_fill_points;
  };

//+------------------------------------------------------------------+
//| Internal: fixed-size ring buffer of ticks for one symbol          |
//+------------------------------------------------------------------+
class CEMTickRing
  {
private:
   string            m_symbol;
   long              m_msc[];
   double            m_bid[];
   double            m_ask[];
   int               m_size;
   int               m_head;      // next write index
   int               m_count;     // valid entries <= m_size
   long              m_last_msc;

public:
   void Init(const string symbol, const int size)
     {
      m_symbol = symbol;
      m_size   = MathMax(size, 8);
      ArrayResize(m_msc, m_size);
      ArrayResize(m_bid, m_size);
      ArrayResize(m_ask, m_size);
      m_head = 0;
      m_count = 0;
      m_last_msc = 0;
     }

   string Symbol() const { return m_symbol; }

   //--- pull the current tick via polling; no-op if it hasn't changed
   void Poll()
     {
      MqlTick tick;
      if(!SymbolInfoTick(m_symbol, tick)) return;
      if(tick.time_msc == m_last_msc) return;
      Push(tick.time_msc, tick.bid, tick.ask);
     }

   void Push(const long msc, const double bid, const double ask)
     {
      m_msc[m_head] = msc;
      m_bid[m_head] = bid;
      m_ask[m_head] = ask;
      m_head = (m_head + 1) % m_size;
      if(m_count < m_size) m_count++;
      m_last_msc = msc;
     }

   long LastMsc() const { return m_last_msc; }
   double LastBid() const { return (m_count > 0) ? m_bid[(m_head - 1 + m_size) % m_size] : 0.0; }
   double LastAsk() const { return (m_count > 0) ? m_ask[(m_head - 1 + m_size) % m_size] : 0.0; }

   //--- spread stats (points) over [reference_msc - window_ms, reference_msc]
   void AggregateWindow(const long reference_msc, const int window_ms,
                         double &avg_pts, double &median_pts, double &min_pts, double &max_pts,
                         int &tick_count)
     {
      avg_pts = 0.0; median_pts = 0.0; min_pts = 0.0; max_pts = 0.0; tick_count = 0;
      if(m_count == 0) return;
      double point = SymbolInfoDouble(m_symbol, SYMBOL_POINT);
      if(point <= 0) return;

      double vals[];
      double sum = 0.0;
      int idx = (m_head - 1 + m_size) % m_size;
      for(int i = 0; i < m_count; i++)
        {
         if(m_msc[idx] > reference_msc) { idx = (idx - 1 + m_size) % m_size; continue; } // future tick, skip
         if(reference_msc - m_msc[idx] > window_ms) break; // ring is time-ordered; older than window -> done
         double spread_pts = (m_ask[idx] - m_bid[idx]) / point;
         ArrayResize(vals, tick_count + 1);
         vals[tick_count] = spread_pts;
         sum += spread_pts;
         if(tick_count == 0 || spread_pts < min_pts) min_pts = spread_pts;
         if(tick_count == 0 || spread_pts > max_pts) max_pts = spread_pts;
         tick_count++;
         idx = (idx - 1 + m_size) % m_size;
        }
      if(tick_count > 0)
        {
         avg_pts = sum / tick_count;
         ArraySort(vals);
         if(tick_count % 2 == 1)
            median_pts = vals[tick_count / 2];
         else
            median_pts = 0.5 * (vals[tick_count / 2 - 1] + vals[tick_count / 2]);
        }
     }

   //--- compact JSON tick tail covering [from_msc, to_msc], capped at max_points (most recent kept if exceeded)
   string TailJson(const long from_msc, const long to_msc, const int max_points)
     {
      long   sel_msc[]; double sel_bid[]; double sel_ask[];
      int    n = 0;
      int    idx = (m_head - 1 + m_size) % m_size;
      for(int i = 0; i < m_count; i++)
        {
         if(m_msc[idx] <= to_msc && m_msc[idx] >= from_msc)
           {
            ArrayResize(sel_msc, n + 1); ArrayResize(sel_bid, n + 1); ArrayResize(sel_ask, n + 1);
            sel_msc[n] = m_msc[idx]; sel_bid[n] = m_bid[idx]; sel_ask[n] = m_ask[idx];
            n++;
           }
         if(m_msc[idx] < from_msc) break;
         idx = (idx - 1 + m_size) % m_size;
        }
      int start = (n > max_points) ? n - max_points : 0;
      string json = "[";
      for(int i = n - 1; i >= start; i--) // chronological order
        {
         json += StringFormat("%s[%I64d,%.5f,%.5f]", (i < n - 1 ? "," : ""), sel_msc[i], sel_bid[i], sel_ask[i]);
        }
      json += "]";
      return json;
     }
  };

//--- module state
CEMTickRing      *g_em_rings[];
string            g_em_symbols[];
datetime          g_em_last_seen[];

int               g_em_tick_buffer_size  = 600;
int               g_em_max_symbols       = 10;
int               g_em_idle_minutes      = 60;
int               g_em_tail_lookback_ms  = 2000;
int               g_em_tail_max_points   = 50;
bool              g_em_persist_sqlite    = true;

int               g_em_db = INVALID_HANDLE;

EMExecEvent       g_em_last_event;
bool              g_em_has_last_event    = false;

int               g_em_count_all         = 0;
int               g_em_count_timed       = 0;
int               g_em_count_spread      = 0;
int               g_em_count_slippage    = 0;
double            g_em_sum_slippage_pts  = 0.0;
double            g_em_sum_slippage_mny  = 0.0;
double            g_em_sum_execution_ms  = 0.0;
double            g_em_sum_spread_fill   = 0.0;

//--- Recent-events ring: the last N LIVE events (not backfill), for the Standard dashboard's
//--- per-symbol drill-down and "recent fills" list. Backfill goes straight to SQLite via
//--- EM_PersistEvent and never enters this ring, so the dashboard reflects live session activity.
#define EM_RECENT_MAX 256
EMExecEvent       g_em_recent[EM_RECENT_MAX];
int               g_em_recent_head       = 0;   // next write index
int               g_em_recent_count      = 0;   // valid entries <= EM_RECENT_MAX

//+------------------------------------------------------------------+
//| Internal: escape single quotes for SQL string literals            |
//+------------------------------------------------------------------+
string EM_SqlEscape(const string s)
  {
   string out = s;
   StringReplace(out, "'", "''");
   return out;
  }

//+------------------------------------------------------------------+
//| Internal: account trade mode as a short string. Only REAL should  |
//| ever be uploaded to the central backend -- demo/contest data is   |
//| not representative and must be filtered at the upload boundary.   |
//+------------------------------------------------------------------+
string EM_AccountTypeStr()
  {
   switch((ENUM_ACCOUNT_TRADE_MODE)AccountInfoInteger(ACCOUNT_TRADE_MODE))
     {
      case ACCOUNT_TRADE_MODE_REAL:    return "REAL";
      case ACCOUNT_TRADE_MODE_DEMO:    return "DEMO";
      case ACCOUNT_TRADE_MODE_CONTEST: return "CONTEST";
     }
   return "UNKNOWN";
  }

//+------------------------------------------------------------------+
//| Internal: CREATE TABLE statement                                  |
//+------------------------------------------------------------------+
string EM_CreateTableSql()
  {
   return "CREATE TABLE IF NOT EXISTS executions ("
          "id INTEGER PRIMARY KEY AUTOINCREMENT,"
          "event_time TEXT, account_login INTEGER, broker TEXT, server TEXT, currency TEXT, account_type TEXT,"
          "symbol TEXT, deal_ticket INTEGER, order_ticket INTEGER, position_id INTEGER,"
          "deal_type TEXT, entry_type TEXT, order_type TEXT, volume REAL, magic INTEGER, comment TEXT,"
          "requested_price REAL, fill_price REAL, slippage_points REAL, slippage_money REAL,"
          "slippage_valid INTEGER, order_data_ok INTEGER, exec_metrics_valid INTEGER,"
          "setup_time_msc INTEGER, deal_time_msc INTEGER,"
          "execution_ms INTEGER, ping_us INTEGER, spread_at_fill_points REAL, spread_avg_60s_points REAL,"
          "spread_median_60s_points REAL, spread_min_60s_points REAL, spread_max_60s_points REAL,"
          "tick_count_60s INTEGER, tail_ticks_json TEXT, uploaded INTEGER DEFAULT 0,"
          "backfilled INTEGER DEFAULT 0,"
          "UNIQUE(account_login, deal_ticket))";
  }

//+------------------------------------------------------------------+
//| Internal: does a column already exist on the executions table?    |
//| Used to guard ALTER TABLE so migrations don't log a "duplicate    |
//| column name" error on every load once the column is present.      |
//+------------------------------------------------------------------+
bool EM_ColumnExists(const string column)
  {
   if(g_em_db == INVALID_HANDLE) return false;
   bool exists = false;
   string q = StringFormat("SELECT COUNT(*) FROM pragma_table_info('executions') WHERE name='%s'", column);
   int req = DatabasePrepare(g_em_db, q);
   if(req != INVALID_HANDLE)
     {
      long n = 0;
      if(DatabaseRead(req)) DatabaseColumnLong(req, 0, n);
      DatabaseFinalize(req);
      exists = (n > 0);
     }
   return exists;
  }

//+------------------------------------------------------------------+
//| Internal: open (or create) the shared database                   |
//+------------------------------------------------------------------+
bool EM_OpenDb()
  {
   g_em_db = DatabaseOpen(EM_DB_PATH, DATABASE_OPEN_READWRITE | DATABASE_OPEN_CREATE | DATABASE_OPEN_COMMON);
   if(g_em_db == INVALID_HANDLE)
     {
      Print("ExecMonitor: DatabaseOpen failed, error ", GetLastError());
      return false;
     }
   // Several broker terminals on one machine share this Common-folder database, so writes
   // from different instances contend for the lock. Let a writer wait up to 5s for the lock
   // instead of failing immediately with "database is locked".
   DatabaseExecute(g_em_db, "PRAGMA busy_timeout=5000");
   if(!DatabaseExecute(g_em_db, EM_CreateTableSql()))
     {
      Print("ExecMonitor: create table failed, error ", GetLastError());
      DatabaseClose(g_em_db);
      g_em_db = INVALID_HANDLE;
      return false;
     }
   // Migrate databases created before newer columns existed. Guarded by a column-exists
   // check so an already-migrated database doesn't log "duplicate column name" on every load.
   if(!EM_ColumnExists("backfilled"))
      DatabaseExecute(g_em_db, "ALTER TABLE executions ADD COLUMN backfilled INTEGER DEFAULT 0");
   if(!EM_ColumnExists("slippage_valid"))
      DatabaseExecute(g_em_db, "ALTER TABLE executions ADD COLUMN slippage_valid INTEGER DEFAULT 0");
   if(!EM_ColumnExists("currency"))
      DatabaseExecute(g_em_db, "ALTER TABLE executions ADD COLUMN currency TEXT");
   if(!EM_ColumnExists("account_type"))
      DatabaseExecute(g_em_db, "ALTER TABLE executions ADD COLUMN account_type TEXT");
   return true;
  }

//+------------------------------------------------------------------+
//| Internal: persist one event as a row                              |
//+------------------------------------------------------------------+
void EM_PersistEvent(const EMExecEvent &ev)
  {
   if(g_em_db == INVALID_HANDLE) return;

   string sql = StringFormat(
      "INSERT OR IGNORE INTO executions (event_time,account_login,broker,server,currency,account_type,symbol,deal_ticket,order_ticket,"
      "position_id,deal_type,entry_type,order_type,volume,magic,comment,requested_price,fill_price,slippage_points,"
      "slippage_money,slippage_valid,order_data_ok,exec_metrics_valid,setup_time_msc,deal_time_msc,execution_ms,ping_us,"
      "spread_at_fill_points,spread_avg_60s_points,spread_median_60s_points,spread_min_60s_points,"
      "spread_max_60s_points,tick_count_60s,tail_ticks_json,backfilled) "
      "VALUES ('%s',%I64d,'%s','%s','%s','%s','%s',%I64u,%I64u,%I64d,'%s','%s','%s',%.2f,%I64d,'%s',%.5f,%.5f,%.2f,%.2f,"
      "%d,%d,%d,%I64d,%I64d,%I64d,%I64d,%.2f,%.2f,%.2f,%.2f,%.2f,%d,'%s',%d)",
      TimeToString(ev.event_time, TIME_DATE | TIME_SECONDS),
      (long)AccountInfoInteger(ACCOUNT_LOGIN),
      EM_SqlEscape(AccountInfoString(ACCOUNT_COMPANY)),
      EM_SqlEscape(AccountInfoString(ACCOUNT_SERVER)),
      EM_SqlEscape(AccountInfoString(ACCOUNT_CURRENCY)),
      EM_AccountTypeStr(),
      EM_SqlEscape(ev.symbol),
      ev.deal_ticket, ev.order_ticket, ev.position_id,
      ev.deal_type, ev.entry_type, EM_SqlEscape(ev.order_type), ev.volume, ev.magic, EM_SqlEscape(ev.comment),
      ev.requested_price, ev.fill_price, ev.slippage_points, ev.slippage_money,
      ev.slippage_valid ? 1 : 0, ev.order_data_ok ? 1 : 0, ev.exec_metrics_valid ? 1 : 0,
      ev.setup_time_msc, ev.deal_time_msc, ev.execution_ms, ev.ping_us,
      ev.spread_at_fill_points, ev.spread_avg_60s_points, ev.spread_median_60s_points,
      ev.spread_min_60s_points, ev.spread_max_60s_points, ev.tick_count_60s,
      EM_SqlEscape(ev.tail_ticks_json), ev.backfilled ? 1 : 0);

   if(!DatabaseExecute(g_em_db, sql))
      Print("ExecMonitor: insert failed, error ", GetLastError());
  }

//+------------------------------------------------------------------+
//| Internal: find symbol slot, creating/evicting as needed           |
//+------------------------------------------------------------------+
int EM_TrackSymbol(const string symbol)
  {
   int n = ArraySize(g_em_symbols);
   for(int i = 0; i < n; i++)
      if(g_em_symbols[i] == symbol)
        {
         g_em_last_seen[i] = TimeCurrent();
         return i;
        }

   int idx;
   if(n < g_em_max_symbols)
     {
      idx = n;
      ArrayResize(g_em_symbols, n + 1);
      ArrayResize(g_em_last_seen, n + 1);
      ArrayResize(g_em_rings, n + 1);
      g_em_rings[idx] = new CEMTickRing();
     }
   else
     {
      // evict least-recently-seen slot
      idx = 0;
      datetime oldest = g_em_last_seen[0];
      for(int i = 1; i < n; i++)
         if(g_em_last_seen[i] < oldest) { oldest = g_em_last_seen[i]; idx = i; }
     }

   g_em_symbols[idx] = symbol;
   g_em_last_seen[idx] = TimeCurrent();
   g_em_rings[idx].Init(symbol, g_em_tick_buffer_size);
   return idx;
  }

//+------------------------------------------------------------------+
//| Internal: locate an already-tracked symbol's ring index, or -1    |
//+------------------------------------------------------------------+
int EM_FindSymbol(const string symbol)
  {
   int n = ArraySize(g_em_symbols);
   for(int i = 0; i < n; i++)
      if(g_em_symbols[i] == symbol) return i;
   return -1;
  }

//+------------------------------------------------------------------+
//| Internal: drop symbols idle longer than g_em_idle_minutes          |
//+------------------------------------------------------------------+
void EM_CleanupIdleSymbols()
  {
   datetime cutoff = TimeCurrent() - g_em_idle_minutes * 60;
   int n = ArraySize(g_em_symbols);
   for(int i = n - 1; i >= 0; i--)
     {
      if(g_em_last_seen[i] >= cutoff) continue;
      delete g_em_rings[i];
      for(int k = i; k < n - 1; k++)
        {
         g_em_symbols[k]   = g_em_symbols[k + 1];
         g_em_last_seen[k] = g_em_last_seen[k + 1];
         g_em_rings[k]     = g_em_rings[k + 1];
        }
      n--;
      ArrayResize(g_em_symbols, n);
      ArrayResize(g_em_last_seen, n);
      ArrayResize(g_em_rings, n);
     }
  }

//+------------------------------------------------------------------+
//| Internal: fill the deal- and order-derived fields of an event     |
//| (execution time, slippage, order type). Shared by the live path   |
//| and the history backfill. Returns false for non-BUY/SELL deals.   |
//| Does NOT touch ping, spread context, or the backfilled flag --    |
//| those are the caller's responsibility.                            |
//+------------------------------------------------------------------+
bool EM_BuildBaseEvent(const ulong deal_ticket, EMExecEvent &ev)
  {
   if(!HistoryDealSelect(deal_ticket)) return false;

   ENUM_DEAL_TYPE dtype = (ENUM_DEAL_TYPE)HistoryDealGetInteger(deal_ticket, DEAL_TYPE);
   if(dtype != DEAL_TYPE_BUY && dtype != DEAL_TYPE_SELL) return false; // skip balance/credit/correction entries

   string symbol = HistoryDealGetString(deal_ticket, DEAL_SYMBOL);
   if(symbol == "") return false;

   ev.event_time    = (datetime)HistoryDealGetInteger(deal_ticket, DEAL_TIME);
   ev.symbol        = symbol;
   ev.deal_ticket   = deal_ticket;
   ev.order_ticket  = HistoryDealGetInteger(deal_ticket, DEAL_ORDER);
   ev.position_id   = HistoryDealGetInteger(deal_ticket, DEAL_POSITION_ID);
   ev.deal_type     = (dtype == DEAL_TYPE_BUY) ? "BUY" : "SELL";
   ev.entry_type    = EnumToString((ENUM_DEAL_ENTRY)HistoryDealGetInteger(deal_ticket, DEAL_ENTRY));
   ev.volume        = HistoryDealGetDouble(deal_ticket, DEAL_VOLUME);
   ev.magic         = HistoryDealGetInteger(deal_ticket, DEAL_MAGIC);
   ev.comment       = HistoryDealGetString(deal_ticket, DEAL_COMMENT);
   ev.fill_price    = HistoryDealGetDouble(deal_ticket, DEAL_PRICE);
   ev.deal_time_msc = HistoryDealGetInteger(deal_ticket, DEAL_TIME_MSC);

   //--- requested price / setup time come from the originating order; not always resolvable
   ev.order_data_ok      = false;
   ev.exec_metrics_valid = false;
   ev.slippage_valid     = false;
   ev.order_type         = "";
   ev.requested_price    = ev.fill_price;
   ev.setup_time_msc     = ev.deal_time_msc;
   ev.execution_ms       = 0;
   ev.slippage_points    = 0.0;
   ev.slippage_money     = 0.0;

   if(ev.order_ticket != 0 && HistoryOrderSelect(ev.order_ticket))
     {
      ENUM_ORDER_TYPE otype = (ENUM_ORDER_TYPE)HistoryOrderGetInteger(ev.order_ticket, ORDER_TYPE);
      ev.order_type      = EnumToString(otype);
      ev.requested_price = HistoryOrderGetDouble(ev.order_ticket, ORDER_PRICE_OPEN);
      ev.setup_time_msc  = HistoryOrderGetInteger(ev.order_ticket, ORDER_TIME_SETUP_MSC);
      ev.execution_ms    = ev.deal_time_msc - ev.setup_time_msc;
      ev.order_data_ok   = true;

      // Execution time and slippage-vs-request are only meaningful for MARKET orders.
      // For pending orders (limit/stop) ORDER_TIME_SETUP is when the order was placed, so
      // setup->deal spans the resting time, not the fill latency; and ORDER_PRICE_OPEN is the
      // pending level, not a requested market price. These fields are still stored, but flagged
      // invalid via exec_metrics_valid so running aggregates and the backend can exclude them.
      bool is_market = (otype == ORDER_TYPE_BUY || otype == ORDER_TYPE_SELL);
      ev.exec_metrics_valid = is_market;

      // Slippage needs a usable requested price. ORDER_PRICE_OPEN is 0 for some market
      // orders (depends on how the sender built the order), and computing fill/point against
      // 0 produces garbage -- so only measure slippage when the requested price is positive,
      // and flag it via slippage_valid so aggregates and the backend can exclude the rest.
      double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
      if(is_market && point > 0 && ev.requested_price > 0)
        {
         double sign = (dtype == DEAL_TYPE_BUY) ? 1.0 : -1.0; // positive = unfavorable to the trader
         double diff = (ev.fill_price - ev.requested_price) * sign;
         ev.slippage_points = diff / point;
         double tick_size  = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
         double tick_value = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE);
         if(tick_size > 0)
            ev.slippage_money = (diff / tick_size) * tick_value * ev.volume; // convert by tick size, not point
         ev.slippage_valid = true;
        }
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Internal: process one live deal into an event and record it       |
//+------------------------------------------------------------------+
void EM_ProcessDeal(const ulong deal_ticket)
  {
   EMExecEvent ev;
   if(!EM_BuildBaseEvent(deal_ticket, ev)) return;

   string symbol   = ev.symbol;
   ev.ping_us      = (long)TerminalInfoInteger(TERMINAL_PING_LAST);
   ev.backfilled   = false;

   //--- spread context from this symbol's ring buffer (may be empty on a cold start)
   EM_TrackSymbol(symbol);
   int idx = EM_FindSymbol(symbol);
   ev.has_spread_context       = false;
   ev.spread_at_fill_points    = 0.0;
   ev.spread_avg_60s_points    = 0.0;
   ev.spread_median_60s_points = 0.0;
   ev.spread_min_60s_points    = 0.0;
   ev.spread_max_60s_points    = 0.0;
   ev.tick_count_60s           = 0;
   ev.tail_ticks_json          = "[]";
   if(idx >= 0)
     {
      double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
      if(point > 0 && g_em_rings[idx].LastMsc() > 0)
        {
         ev.spread_at_fill_points = (g_em_rings[idx].LastAsk() - g_em_rings[idx].LastBid()) / point;
         ev.has_spread_context    = true;
        }

      // Baseline is the spread BEFORE the order, so reference the setup time, not the fill.
      g_em_rings[idx].AggregateWindow(ev.setup_time_msc, 60000,
                                       ev.spread_avg_60s_points, ev.spread_median_60s_points,
                                       ev.spread_min_60s_points, ev.spread_max_60s_points,
                                       ev.tick_count_60s);

      ev.tail_ticks_json = g_em_rings[idx].TailJson(ev.setup_time_msc - g_em_tail_lookback_ms,
                                                     ev.deal_time_msc, g_em_tail_max_points);
     }

   //--- update running aggregates
   g_em_count_all++;
   if(ev.has_spread_context)          // cold-start deals with no tick context must not drag the average
     {
      g_em_sum_spread_fill += ev.spread_at_fill_points;
      g_em_count_spread++;
     }
   if(ev.exec_metrics_valid)          // market orders: execution time is meaningful
     {
      g_em_count_timed++;
      g_em_sum_execution_ms += (double)ev.execution_ms;
     }
   if(ev.slippage_valid)              // slippage also needs a usable requested price
     {
      g_em_count_slippage++;
      g_em_sum_slippage_pts += ev.slippage_points;
      g_em_sum_slippage_mny += ev.slippage_money;
     }

   g_em_last_event = ev;
   g_em_has_last_event = true;

   //--- push into the recent-events ring for the Standard dashboard
   g_em_recent[g_em_recent_head] = ev;
   g_em_recent_head = (g_em_recent_head + 1) % EM_RECENT_MAX;
   if(g_em_recent_count < EM_RECENT_MAX) g_em_recent_count++;

   if(g_em_persist_sqlite && !MQLInfoInteger(MQL_TESTER))
      EM_PersistEvent(ev);
  }

//+------------------------------------------------------------------+
//| Public: initialize the module. Call once from OnInit.             |
//+------------------------------------------------------------------+
void EM_Init(const int tick_buffer_size, const int max_active_symbols, const int idle_minutes,
             const int tail_lookback_ms, const int tail_max_points, const bool persist_sqlite)
  {
   g_em_tick_buffer_size = tick_buffer_size;
   g_em_max_symbols      = max_active_symbols;
   g_em_idle_minutes     = idle_minutes;
   g_em_tail_lookback_ms = tail_lookback_ms;
   g_em_tail_max_points  = tail_max_points;
   g_em_persist_sqlite   = persist_sqlite;

   ArrayResize(g_em_symbols, 0);
   ArrayResize(g_em_last_seen, 0);
   ArrayResize(g_em_rings, 0);

   g_em_count_all = 0; g_em_count_timed = 0; g_em_count_spread = 0; g_em_count_slippage = 0;
   g_em_sum_slippage_pts = 0.0; g_em_sum_slippage_mny = 0.0;
   g_em_sum_execution_ms = 0.0; g_em_sum_spread_fill = 0.0;
   g_em_has_last_event = false;
   g_em_recent_head = 0; g_em_recent_count = 0;

   if(g_em_persist_sqlite && !MQLInfoInteger(MQL_TESTER))
     {
      if(EM_OpenDb())
         Print("ExecMonitor: logging to Common\\Files\\", EM_DB_PATH);
     }

   EM_TrackSymbol(_Symbol); // always track the chart's own symbol
  }

//+------------------------------------------------------------------+
//| Internal: current row count in the executions table (0 on error). |
//+------------------------------------------------------------------+
long EM_RowCount()
  {
   if(g_em_db == INVALID_HANDLE) return 0;
   long n = 0;
   int req = DatabasePrepare(g_em_db, "SELECT COUNT(*) FROM executions");
   if(req != INVALID_HANDLE)
     {
      if(DatabaseRead(req)) DatabaseColumnLong(req, 0, n);
      DatabaseFinalize(req);
     }
   return n;
  }

//+------------------------------------------------------------------+
//| Public: one-shot import of the account's historical deals from    |
//| from_date to now. Reconstructs execution time and slippage (the   |
//| fields that survive in history); ping and spread context are NOT  |
//| recoverable, so those columns are placeholders (ping_us = -1,     |
//| spread fields 0) and rows are flagged backfilled = 1.             |
//|                                                                   |
//| Idempotent: INSERT OR IGNORE + the UNIQUE(account_login,          |
//| deal_ticket) constraint mean re-running never double-inserts, and |
//| live rows already captured are left untouched. Does not update    |
//| the live session aggregates or the panel. Returns deals scanned.  |
//+------------------------------------------------------------------+
int EM_BackfillHistory(const datetime from_date)
  {
   if(g_em_db == INVALID_HANDLE)
     {
      Print("ExecMonitor: backfill skipped, database is not open");
      return 0;
     }
   if(!HistorySelect(from_date, TimeCurrent() + 86400))
     {
      Print("ExecMonitor: backfill HistorySelect failed, error ", GetLastError());
      return 0;
     }

   //--- Collect every deal ticket up front. HistoryDealSelect() (called per deal inside
   //--- EM_BuildBaseEvent) narrows the history cache, which would break index-based
   //--- iteration mid-loop, so the tickets must be captured while the full range is intact.
   int total = HistoryDealsTotal();
   ulong tickets[];
   ArrayResize(tickets, total);
   int nt = 0;
   for(int i = 0; i < total; i++)
     {
      ulong t = HistoryDealGetTicket(i);
      if(t != 0) tickets[nt++] = t;
     }

   long rows_before = EM_RowCount();
   int  candidates  = 0;

   DatabaseTransactionBegin(g_em_db);
   for(int i = 0; i < nt; i++)
     {
      EMExecEvent ev;
      if(!EM_BuildBaseEvent(tickets[i], ev)) continue; // skips non BUY/SELL deals

      ev.ping_us                  = -1;    // unknown for historical fills
      ev.backfilled               = true;
      ev.has_spread_context       = false;
      ev.spread_at_fill_points    = 0.0;
      ev.spread_avg_60s_points    = 0.0;
      ev.spread_median_60s_points = 0.0;
      ev.spread_min_60s_points    = 0.0;
      ev.spread_max_60s_points    = 0.0;
      ev.tick_count_60s           = 0;
      ev.tail_ticks_json          = "[]";

      EM_PersistEvent(ev);
      candidates++;
     }
   DatabaseTransactionCommit(g_em_db);

   long imported = EM_RowCount() - rows_before;
   Print("ExecMonitor: backfill scanned ", total, " deals from ", TimeToString(from_date, TIME_DATE),
         ", ", candidates, " market/pending fills found, ", imported,
         " newly imported (", (candidates - (int)imported), " already present)");
   return (int)imported;
  }

//+------------------------------------------------------------------+
//| Public: release resources. Call once from OnDeinit.               |
//+------------------------------------------------------------------+
void EM_Deinit()
  {
   int n = ArraySize(g_em_rings);
   for(int i = 0; i < n; i++)
      delete g_em_rings[i];
   ArrayResize(g_em_rings, 0);
   ArrayResize(g_em_symbols, 0);
   ArrayResize(g_em_last_seen, 0);

   if(g_em_db != INVALID_HANDLE)
     {
      DatabaseClose(g_em_db);
      g_em_db = INVALID_HANDLE;
     }
  }

//+------------------------------------------------------------------+
//| Public: call from OnTick -- true-resolution sampling of _Symbol   |
//+------------------------------------------------------------------+
void EM_OnTick()
  {
   int idx = EM_TrackSymbol(_Symbol);
   MqlTick tick;
   if(SymbolInfoTick(_Symbol, tick))
      g_em_rings[idx].Push(tick.time_msc, tick.bid, tick.ask);
  }

//+------------------------------------------------------------------+
//| Public: call from OnTimer -- polls other active symbols and       |
//| periodically drops idle ones. Timer interval defines resolution   |
//| for every symbol except the chart's own (see file header).        |
//+------------------------------------------------------------------+
void EM_OnTimer()
  {
   int n = ArraySize(g_em_symbols);
   for(int i = 0; i < n; i++)
      g_em_rings[i].Poll();

   static datetime last_cleanup = 0;
   if(TimeCurrent() - last_cleanup >= 60)
     {
      EM_CleanupIdleSymbols();
      last_cleanup = TimeCurrent();
     }
  }

//+------------------------------------------------------------------+
//| Public: call from OnTradeTransaction with the raw transaction.    |
//+------------------------------------------------------------------+
void EM_OnTradeTransaction(const MqlTradeTransaction &trans)
  {
   if(trans.type == TRADE_TRANSACTION_ORDER_ADD && trans.symbol != "")
     {
      EM_TrackSymbol(trans.symbol); // start collecting context as early as possible
      return;
     }
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
      EM_ProcessDeal(trans.deal);
  }

//+------------------------------------------------------------------+
//| Public: read current session aggregates for a dashboard.          |
//+------------------------------------------------------------------+
void EM_GetAggregateStats(EMAggregateStats &out)
  {
   out.trade_count = g_em_count_all;
   out.timed_count = g_em_count_timed;
   out.avg_slippage_points       = (g_em_count_slippage > 0) ? g_em_sum_slippage_pts / g_em_count_slippage : 0.0;
   out.avg_slippage_money        = (g_em_count_slippage > 0) ? g_em_sum_slippage_mny / g_em_count_slippage : 0.0;
   out.avg_execution_ms          = (g_em_count_timed    > 0) ? g_em_sum_execution_ms / g_em_count_timed    : 0.0;
   out.avg_spread_at_fill_points = (g_em_count_spread > 0) ? g_em_sum_spread_fill / g_em_count_spread : 0.0;
  }

//+------------------------------------------------------------------+
//| Public: most recent execution event, if any.                      |
//+------------------------------------------------------------------+
bool EM_GetLastEvent(EMExecEvent &out)
  {
   if(!g_em_has_last_event) return false;
   out = g_em_last_event;
   return true;
  }

//+------------------------------------------------------------------+
//| Public: recent-events ring accessors for the Standard dashboard.  |
//| Index 0 is the most recent live event; up to EM_RecentCount()-1.  |
//+------------------------------------------------------------------+
int EM_RecentCount()
  {
   return g_em_recent_count;
  }

bool EM_GetRecentEvent(const int i, EMExecEvent &out)
  {
   if(i < 0 || i >= g_em_recent_count) return false;
   int idx = (g_em_recent_head - 1 - i + 2 * EM_RECENT_MAX) % EM_RECENT_MAX;
   out = g_em_recent[idx];
   return true;
  }

//+------------------------------------------------------------------+
//| Public: current spread (points) for a tracked symbol, if known.   |
//+------------------------------------------------------------------+
bool EM_GetCurrentSpread(const string symbol, double &spread_points)
  {
   int idx = EM_FindSymbol(symbol);
   if(idx < 0 || g_em_rings[idx].LastMsc() == 0) return false;
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   if(point <= 0) return false;
   spread_points = (g_em_rings[idx].LastAsk() - g_em_rings[idx].LastBid()) / point;
   return true;
  }
