#property copyright "KakaCrackerBushmaster"
#property tester_file "MT5AutoTrader\\instruments.csv"
#property version   "5.20"

bool g_autoLot = true;
ENUM_TIMEFRAMES g_signalTF = PERIOD_M1;
int g_targetMinutes = 30;

ENUM_TIMEFRAMES TargetBase()
{
   if(g_targetMinutes % 30 == 0) return PERIOD_M30;
   if(g_targetMinutes % 15 == 0) return PERIOD_M15;
   if(g_targetMinutes % 5 == 0) return PERIOD_M5;
   return PERIOD_M1;
}

int TargetBars(const string symbol, const int count, MqlRates &out[])
{
   ENUM_TIMEFRAMES base = TargetBase();
   int factor = g_targetMinutes * 60 / PeriodSeconds(base);
   if(factor == 1) return CopyRates(symbol, base, 1, count, out);
   MqlRates src[];
   int n = CopyRates(symbol, base, 0, (count + 2) * factor, src);
   ArrayResize(out, 0);
   if(n <= 0) return 0;
   long size = g_targetMinutes * 60;
   long now = (long)TimeTradeServer();
   long forming = now - (now % 86400) % size;
   int made = 0;
   ArrayResize(out, n);
   for(int k = 0; k < n; k++)
   {
      long t = (long)src[k].time;
      long start = t - (t % 86400) % size;
      if(start >= forming) break;
      if(made == 0 || (long)out[made - 1].time != start)
      {
         out[made] = src[k];
         out[made].time = (datetime)start;
         made++;
         continue;
      }
      out[made - 1].high = MathMax(out[made - 1].high, src[k].high);
      out[made - 1].low = MathMin(out[made - 1].low, src[k].low);
      out[made - 1].close = src[k].close;
   }

   int first = MathMax(1, made - count);
   for(int k = first; k < made; k++) out[k - first] = out[k];
   made = MathMax(0, made - first);
   ArrayResize(out, made);
   return made;
}

struct SInstrumentConfig
{
   string symbol;
   bool   enabled;
   double lot;
   double maxSpreadPoints;
   double entryBufferPoints;
   double slBufferPoints;
   double touchTolerancePoints;
   double secondLot;
};

enum ENUM_AMA_RELATION
{
   REL_UNKNOWN,
   REL_FULL_ABOVE,
   REL_FULL_BELOW,
   REL_TOUCHING
};

enum ENUM_AMA_CHECK
{
   CHECK_PENDING,
   CHECK_MATCH,
   CHECK_MISMATCH,
   CHECK_UNAVAILABLE
};

struct SInstrumentState
{
   SInstrumentConfig cfg;
   bool     symbolValid;
   string   status;
   int      digits;
   double   point;
   int      amaHandle;
   int      refHandle;
   double   bid;
   double   ask;
   double   spreadPoints;
   datetime tickTime;
   datetime lastM1Open;
   datetime lastM30Open;
   bool     hasM1;
   bool     hasM30;
   MqlRates m1;
   MqlRates m30;
   double   ama;
   ENUM_AMA_RELATION relation;
   ENUM_AMA_CHECK    amaCheck;
   double   amaMaxDiffPoints;
   string   lotStatus;
   bool     historyDone;
   string   lastSignal;
};

string RelationText(const ENUM_AMA_RELATION r)
{
   if(r == REL_FULL_ABOVE) return "FULL ABOVE";
   if(r == REL_FULL_BELOW) return "FULL BELOW";
   if(r == REL_TOUCHING)   return "TOUCHING";
   return "-";
}

string CheckText(const ENUM_AMA_CHECK c)
{
   if(c == CHECK_MATCH)       return "MATCH";
   if(c == CHECK_MISMATCH)    return "MISMATCH";
   if(c == CHECK_UNAVAILABLE) return "NO REF";
   return "PENDING";
}

class CTradeLogger
{
private:
   bool m_warned;

   string DayTag()
   {
      MqlDateTime t;
      TimeToStruct(TimeTradeServer(), t);
      return StringFormat("%04d%02d%02d", t.year, t.mon, t.day);
   }

   void Append(const string file, const string header, const string line)
   {
      int h = FileOpen(file, FILE_READ|FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
      if(h == INVALID_HANDLE)
      {
         if(!m_warned)
            Print("MAT: cannot write ", file, ", error ", GetLastError(), " (is it open in Excel?)");
         m_warned = true;
         return;
      }
      m_warned = false;
      if(FileSize(h) == 0 && header != "")
         FileWriteString(h, header + "\r\n");
      FileSeek(h, 0, SEEK_END);
      FileWriteString(h, line + "\r\n");
      FileClose(h);
   }

public:
   void Init()
   {
      m_warned = false;
      FolderCreate("MT5AutoTrader");
   }

   void Event(const string level, const string symbol, const string message)
   {
      Print("KCB [", level, "] ", symbol, " ", message);
      string clean = message;
      StringReplace(clean, ",", ";");
      Append("MT5AutoTrader\\events_" + DayTag() + ".csv", "server_time,level,symbol,message",
             TimeToString(TimeTradeServer(), TIME_DATE|TIME_SECONDS) + "," + level + "," + symbol + "," + clean);
   }

   void Signal(const string file, const string line)
   {
      Append("MT5AutoTrader\\" + file, "signal_id,symbol,side,setup,confirm_bar_time,entry_level,stop_entry", line);
   }

   void Bar(const string symbol, const int digits, const MqlRates &bar, const double ama,
            const string relation, const double spreadPoints)
   {
      string line = TimeToString(bar.time, TIME_DATE|TIME_MINUTES) + "," + symbol + "," +
                    DoubleToString(bar.open, digits) + "," + DoubleToString(bar.high, digits) + "," +
                    DoubleToString(bar.low, digits) + "," + DoubleToString(bar.close, digits) + "," +
                    DoubleToString(ama, digits + 2) + "," + relation + "," + DoubleToString(spreadPoints, 0);
      Append("MT5AutoTrader\\bars_" + DayTag() + ".csv",
             "bar_open_time,symbol,open,high,low,close,ama,relation,spread_points_at_read", line);
   }
};

class CInstrumentConfig
{
private:

   bool ParseNumber(string text, double &value)
   {
      StringTrimLeft(text);
      StringTrimRight(text);
      value = -1.0;
      if(text == "") return true;
      int dots = 0;
      for(int i = 0; i < StringLen(text); i++)
      {
         ushort c = StringGetCharacter(text, i);
         if(c == '.') { dots++; continue; }
         if(c < '0' || c > '9') return false;
      }
      if(dots > 1 || text == ".") return false;
      value = StringToDouble(text);
      return true;
   }

   bool CreateDefault(const string file)
   {
      int h = FileOpen(file, FILE_WRITE|FILE_TXT|FILE_ANSI);
      if(h == INVALID_HANDLE) return false;
      FileWriteString(h, "# symbol,enabled,lot,max_spread_points,entry_buffer_points,sl_buffer_points,touch_tolerance_points,second_entry_lot\r\n");
      FileWriteString(h, "# Leave a value empty if you have not decided it. Use the exact Market Watch names.\r\n");
      FileWriteString(h, "NAS100.x,1,0.10,,,,\r\n");
      FileWriteString(h, "US30.x,1,0.03,,,,\r\n");
      FileWriteString(h, "GER40.x,1,,,,,\r\n");
      FileWriteString(h, "UK100.x,1,,,,,\r\n");
      FileWriteString(h, "XAUUSD.x,1,,,,,\r\n");
      FileClose(h);
      return true;
   }

public:
   bool Load(const string file, SInstrumentConfig &list[], CTradeLogger &logger)
   {
      ArrayResize(list, 0);
      if(!FileIsExist(file))
      {
         if(!CreateDefault(file))
         {
            logger.Event("ERROR", "", "Cannot create " + file + ", error " + IntegerToString(GetLastError()));
            return false;
         }
         logger.Event("INFO", "", "Created default config MQL5\\Files\\" + file);
      }
      int h = FileOpen(file, FILE_READ|FILE_TXT|FILE_ANSI|FILE_SHARE_READ);
      if(h == INVALID_HANDLE)
      {
         logger.Event("ERROR", "", "Cannot open " + file + ", error " + IntegerToString(GetLastError()));
         return false;
      }
      bool ok = true;
      int lineNo = 0;
      while(!FileIsEnding(h))
      {
         string line = FileReadString(h);
         lineNo++;
         StringTrimLeft(line);
         StringTrimRight(line);
         if(line == "" || StringGetCharacter(line, 0) == '#') continue;

         string part[];
         int n = StringSplit(line, ',', part);
         string where = "Config line " + IntegerToString(lineNo) + ": ";
         if(n < 2 || n > 8)
         {
            logger.Event("ERROR", "", where + "expected 2 to 8 comma-separated values");
            ok = false;
            continue;
         }
         ArrayResize(part, 8);
         for(int i = 0; i < 8; i++)
         {
            StringTrimLeft(part[i]);
            StringTrimRight(part[i]);
         }

         SInstrumentConfig c;
         c.symbol = part[0];
         c.enabled = (part[1] == "1");
         if(c.symbol == "" || (part[1] != "0" && part[1] != "1"))
         {
            logger.Event("ERROR", c.symbol, where + "symbol is required and enabled must be 0 or 1");
            ok = false;
            continue;
         }
         if(!ParseNumber(part[2], c.lot) || !ParseNumber(part[3], c.maxSpreadPoints) ||
            !ParseNumber(part[4], c.entryBufferPoints) || !ParseNumber(part[5], c.slBufferPoints) ||
            !ParseNumber(part[6], c.touchTolerancePoints) || !ParseNumber(part[7], c.secondLot))
         {
            logger.Event("ERROR", c.symbol, where + "invalid number (use a dot for decimals)");
            ok = false;
            continue;
         }
         bool duplicate = false;
         for(int i = 0; i < ArraySize(list); i++)
            if(list[i].symbol == c.symbol) duplicate = true;
         if(duplicate)
         {
            logger.Event("ERROR", c.symbol, where + "duplicate symbol");
            ok = false;
            continue;
         }
         int size = ArraySize(list);
         ArrayResize(list, size + 1);
         list[size] = c;
      }
      FileClose(h);
      if(ok && ArraySize(list) == 0)
      {
         logger.Event("ERROR", "", "No instruments in " + file);
         return false;
      }
      return ok;
   }
};

class CMarketDataEngine
{
public:

   string SimilarSymbols(const string wanted)
   {
      string key = wanted;
      int dot = StringFind(key, ".");
      if(dot > 0) key = StringSubstr(key, 0, dot);
      StringToUpper(key);

      string keys[];
      int count = StringSplit(key, '|', keys);
      if(key == "NAS100" || key == "US100" || key == "USTEC") count = StringSplit("NAS100|US100|USTEC", '|', keys);
      else if(key == "US30" || key == "DJ30")                 count = StringSplit("US30|DJ30|WS30", '|', keys);
      else if(key == "GER40" || key == "DE40")                count = StringSplit("GER40|DE40|DAX", '|', keys);
      else if(key == "UK100")                                 count = StringSplit("UK100|FTSE", '|', keys);
      else if(key == "XAUUSD" || key == "GOLD")               count = StringSplit("XAUUSD|GOLD", '|', keys);

      string found = "";
      int hits = 0;
      for(int i = 0; i < SymbolsTotal(false) && hits < 6; i++)
      {
         string name = SymbolName(i, false);
         string upper = name;
         StringToUpper(upper);
         for(int k = 0; k < count; k++)
         {
            if(StringFind(upper, keys[k]) < 0) continue;
            found += (hits > 0 ? " " : "") + name;
            hits++;
            break;
         }
      }
      return found;
   }

   bool ValidateSymbol(const string symbol, int &digits, double &point, string &reason)
   {
      bool custom = false;
      if(!SymbolExist(symbol, custom))
      {
         string similar = SimilarSymbols(symbol);
         reason = "not found at this broker" + (similar != "" ? ". Similar: " + similar : "");
         return false;
      }
      if(!SymbolSelect(symbol, true))
      {
         reason = "cannot be added to Market Watch, error " + IntegerToString(GetLastError());
         return false;
      }
      digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
      point = SymbolInfoDouble(symbol, SYMBOL_POINT);
      if(point <= 0.0)
      {
         reason = "broker reports no point size yet";
         return false;
      }
      reason = "";
      return true;
   }

   string SpecificationText(const string symbol)
   {
      int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
      return "digits=" + IntegerToString(digits) +
             " point=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_POINT), digits) +
             " tickSize=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE), digits) +
             " tickValue=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE), 5) +
             " contract=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_CONTRACT_SIZE), 2) +
             " volMin=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN), 2) +
             " volMax=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX), 2) +
             " volStep=" + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP), 2) +
             " stopsLevel=" + IntegerToString(SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL)) +
             " execution=" + EnumToString((ENUM_SYMBOL_TRADE_EXECUTION)SymbolInfoInteger(symbol, SYMBOL_TRADE_EXEMODE)) +
             " filling=" + IntegerToString(SymbolInfoInteger(symbol, SYMBOL_FILLING_MODE));
   }

   bool ReadQuote(const string symbol, double &bid, double &ask, datetime &tickTime)
   {
      MqlTick tick;
      if(!SymbolInfoTick(symbol, tick) || tick.bid <= 0.0 || tick.ask <= 0.0)
         return false;
      bid = tick.bid;
      ask = tick.ask;
      tickTime = tick.time;
      return true;
   }

   bool ReadLastClosed(const string symbol, const ENUM_TIMEFRAMES tf, MqlRates &bar)
   {
      MqlRates rates[];
      if(CopyRates(symbol, tf, 1, 1, rates) != 1)
         return false;
      bar = rates[0];
      return true;
   }
};

class CAMAEngine
{
private:
   int                m_period, m_fast, m_slow, m_compareBars;
   ENUM_APPLIED_PRICE m_price;
   string             m_reference;
   double             m_tolerancePoints;

public:
   void Init(const int period, const int fast, const int slow, const ENUM_APPLIED_PRICE price,
             const string reference, const int compareBars, const double tolerancePoints)
   {
      m_period = period;
      m_fast = fast;
      m_slow = slow;
      m_price = price;
      m_reference = reference;
      m_compareBars = compareBars;
      m_tolerancePoints = tolerancePoints;
   }

   int CreateNative(const string symbol)
   {
      return iAMA(symbol, g_signalTF, m_period, m_fast, m_slow, 0, m_price);
   }

   int CreateReference(const string symbol)
   {
      if(m_reference == "") return INVALID_HANDLE;
      return iCustom(symbol, g_signalTF, m_reference, m_period, m_fast, m_slow, 0, m_price);
   }

   void Release(const int handle)
   {
      if(handle != INVALID_HANDLE) IndicatorRelease(handle);
   }

   bool ReadClosed(const string symbol, const int handle, MqlRates &bar, double &ama)
   {
      if(handle == INVALID_HANDLE) return false;
      datetime before = iTime(symbol, g_signalTF, 0);
      if(before == 0 || BarsCalculated(handle) < Bars(symbol, g_signalTF)) return false;

      MqlRates rates[];
      double values[];
      if(CopyRates(symbol, g_signalTF, 1, 1, rates) != 1) return false;
      if(CopyBuffer(handle, 0, 1, 1, values) != 1) return false;
      if(iTime(symbol, g_signalTF, 0) != before) return false;
      if(values[0] == EMPTY_VALUE || values[0] <= 0.0) return false;

      bar = rates[0];
      ama = values[0];
      return true;
   }

   bool ReadSeries(const string symbol, const int handle, const int count, MqlRates &rates[], double &values[])
   {
      if(handle == INVALID_HANDLE || count < 1) return false;
      datetime before = iTime(symbol, g_signalTF, 0);
      if(before == 0 || BarsCalculated(handle) < Bars(symbol, g_signalTF)) return false;
      if(CopyRates(symbol, g_signalTF, 1, count, rates) != count) return false;
      if(CopyBuffer(handle, 0, 1, count, values) != count) return false;
      return iTime(symbol, g_signalTF, 0) == before;
   }

   ENUM_AMA_CHECK Compare(const string symbol, const int native, const int reference,
                          const double point, double &maxDiffPoints)
   {
      maxDiffPoints = 0.0;
      if(reference == INVALID_HANDLE) return CHECK_UNAVAILABLE;
      int bars = Bars(symbol, g_signalTF);
      if(bars <= m_compareBars || BarsCalculated(native) < bars || BarsCalculated(reference) < bars)
         return CHECK_PENDING;

      double a[], b[];
      if(CopyBuffer(native, 0, 1, m_compareBars, a) != m_compareBars) return CHECK_PENDING;
      if(CopyBuffer(reference, 0, 1, m_compareBars, b) != m_compareBars) return CHECK_PENDING;

      for(int i = 0; i < m_compareBars; i++)
      {
         if(a[i] == EMPTY_VALUE || b[i] == EMPTY_VALUE) return CHECK_MISMATCH;
         maxDiffPoints = MathMax(maxDiffPoints, MathAbs(a[i] - b[i]) / point);
      }
      return maxDiffPoints <= m_tolerancePoints ? CHECK_MATCH : CHECK_MISMATCH;
   }

   ENUM_AMA_RELATION Relation(const MqlRates &bar, const double ama)
   {
      if(bar.low > ama)  return REL_FULL_ABOVE;
      if(bar.high < ama) return REL_FULL_BELOW;
      return REL_TOUCHING;
   }
};

struct SSignal
{
   int      direction;
   string   setup;
   datetime barTime;
   double   level;
   int      spread;
};

class CSignalEngine
{
private:
   int  m_minTrend;
   bool m_fromClose;

   int BarDirection(const MqlRates &bar)
   {
      if(bar.close > bar.open) return 1;
      if(bar.close < bar.open) return -1;
      return 0;
   }

   bool Confirms(const int d, const MqlRates &bar, const double ama)
   {
      return BarDirection(bar) == d && d * (bar.close - ama) > 0.0;
   }
   bool Touch(const MqlRates &bar, const double ama, const double tol)
   {
      return bar.high >= ama - tol && bar.low <= ama + tol;
   }
   bool Full(const int d, const MqlRates &bar, const double ama, const double tol)
   {
      return d < 0 ? bar.high < ama - tol : bar.low > ama + tol;
   }
   bool TrendBefore(const int d, const MqlRates &rates[], const double &ama[], const int t, const double tol)
   {
      if(m_minTrend <= 0) return true;
      if(t < m_minTrend) return false;
      for(int k = t - m_minTrend; k < t; k++)
         if(!Full(d, rates[k], ama[k], tol)) return false;
      return true;
   }

   double Side(const int d, const MqlRates &bar, const double ama) { return d * (bar.close - ama); }

   bool BreakCandle(const int d, const MqlRates &rates[], const double &ama[], const int c)
   {
      return c >= 1 && Confirms(d, rates[c], ama[c]) && Side(d, rates[c-1], ama[c-1]) <= 0.0;
   }
   double BreakLevel(const int d, const MqlRates &rates[], const double &ama[], const int c)
   {
      if(m_fromClose) return rates[c].close;
      double level = d < 0 ? rates[c].low : rates[c].high;
      if(Confirms(d, rates[c+1], ama[c+1]))
         level = d < 0 ? MathMin(level, rates[c+1].low) : MathMax(level, rates[c+1].high);
      return level;
   }

   bool BreakWaiting(const int d, const MqlRates &rates[], const double &ama[], const int i)
   {
      for(int c = i - 1; c >= 1 && c >= i - 60; c--)
      {
         if(Side(d, rates[c], ama[c]) <= 0.0 && Side(d, rates[c+1], ama[c+1]) <= 0.0)
            return false;
         if(!BreakCandle(d, rates, ama, c)) continue;
         double level = BreakLevel(d, rates, ama, c);
         for(int k = c + 2; k < i; k++)
            if(d < 0 ? rates[k].low < level : rates[k].high > level) return false;
         return true;
      }
      return false;
   }

   string TouchKind(const int d, const MqlRates &rates[], const double &ama[], const int i, const double tol)
   {
      if(!Confirms(d, rates[i], ama[i]) || Side(d, rates[i-1], ama[i-1]) <= 0.0 && !Touch(rates[i-1], ama[i-1], tol))
         return "";
      if(Side(d, rates[i-1], ama[i-1]) > 0.0 && Touch(rates[i], ama[i], tol) && TrendBefore(d, rates, ama, i, tol))
         return "TOUCH";
      if(Touch(rates[i-1], ama[i-1], tol) && !Confirms(d, rates[i-1], ama[i-1]) &&
         TrendBefore(d, rates, ama, i - 1, tol)) return "NEXT";
      return "";
   }

public:
   void Init(const int minTrend, const bool fromClose)
   {
      m_minTrend = minTrend;
      m_fromClose = fromClose;
   }

   bool Detect(const MqlRates &rates[], const double &ama[], const int i, const double tol, SSignal &s)
   {
      if(i < 2 || i >= ArraySize(rates) || i >= ArraySize(ama)) return false;
      for(int d = -1; d <= 1; d += 2)
      {
         string kind = "";
         double level = 0.0;
         if(BreakCandle(d, rates, ama, i - 1) && Side(d, rates[i], ama[i]) > 0.0)
         {
            kind = Confirms(d, rates[i], ama[i]) ? "BREAK" : "PULLBACK";
            level = BreakLevel(d, rates, ama, i - 1);
         }
         else
         {

            if(BreakCandle(d, rates, ama, i)) continue;
            kind = TouchKind(d, rates, ama, i, tol);
            if(kind == "" || BreakWaiting(d, rates, ama, i)) continue;
            if(i >= 3 && TouchKind(d, rates, ama, i - 1, tol) != "") continue;
            level = m_fromClose ? rates[i].close : (d < 0 ? rates[i].low : rates[i].high);
         }
         s.direction = d;
         s.setup = kind;
         s.barTime = rates[i].time;
         s.level = level;
         s.spread = rates[i].spread;
         return true;
      }
      return false;
   }
};

class CComplianceMonitor
{
private:
   double m_capital, m_marginWarn, m_marginHard, m_floatingLimit;
   int    m_lastLevel;
   string m_lastOpposite;

public:
   string Line;
   int    Level;

   void SetCapital(const double capital) { m_capital = capital; }

   void Init(const double capital, const double marginWarn, const double marginHard, const double floatingLimit)
   {
      m_capital = capital;
      m_marginWarn = marginWarn;
      m_marginHard = marginHard;
      m_floatingLimit = floatingLimit;
      m_lastLevel = 0;
      m_lastOpposite = "";
      Line = "";
      Level = 0;
   }

   string OppositePositions()
   {
      int total = PositionsTotal();
      for(int i = 0; i < total; i++)
      {
         string symbol = PositionGetSymbol(i);
         long type = PositionGetInteger(POSITION_TYPE);
         for(int j = i + 1; j < total; j++)
            if(PositionGetSymbol(j) == symbol && PositionGetInteger(POSITION_TYPE) != type)
               return symbol;
      }
      return "";
   }

   void Update(CTradeLogger &logger)
   {
      double equity = AccountInfoDouble(ACCOUNT_EQUITY);
      double margin = AccountInfoDouble(ACCOUNT_MARGIN);
      double usage = equity > 0.0 ? 100.0 * margin / equity : 0.0;
      double floating = AccountInfoDouble(ACCOUNT_PROFIT);

      Level = 0;
      if(usage >= m_marginWarn) Level = 1;
      if(usage > m_marginHard) Level = 2;
      string loss = "set InpInitialCapital";
      if(m_capital > 0.0)
      {
         double lossPct = 100.0 * MathMax(0.0, -floating) / m_capital;
         loss = DoubleToString(lossPct, 2) + "%";
         if(m_floatingLimit > 0.0)
         {
            loss += " of " + DoubleToString(m_floatingLimit, 2) + "%";
            if(lossPct >= 0.75 * m_floatingLimit) Level = (int)MathMax(Level, 1);
            if(lossPct >= m_floatingLimit) Level = 2;
         }
      }
      Line = "Margin " + DoubleToString(usage, 1) + "%  Float loss " + loss;

      if(Level != m_lastLevel)
      {
         logger.Event(Level == 2 ? "CRITICAL" : (Level == 1 ? "WARN" : "INFO"), "", "Account risk: " + Line);
         if(Level == 2) Alert("KakaCrackerBushmaster CRITICAL: " + Line);
         m_lastLevel = Level;
      }
      string opposite = OppositePositions();
      if(opposite != m_lastOpposite)
      {
         if(opposite != "")
         {
            logger.Event("CRITICAL", opposite, "BUY and SELL positions are open together (hedging)");
            Alert("KakaCrackerBushmaster: opposite positions on " + opposite);
         }
         m_lastOpposite = opposite;
      }
      if(opposite != "") { Line += "  HEDGE ON " + opposite; Level = 2; }
   }
};

class CLotSizeManager
{
public:
   bool Validate(const string symbol, const double lot, string &reason)
   {
      if(lot < 0.0) { reason = "NOT SET"; return false; }
      double minLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
      double maxLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);
      double step   = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);
      if(minLot <= 0.0 || step <= 0.0) { reason = "NO BROKER DATA"; return false; }
      if(lot < minLot - 1e-8) { reason = "BELOW MIN " + DoubleToString(minLot, 2); return false; }
      if(lot > maxLot + 1e-8) { reason = "ABOVE MAX " + DoubleToString(maxLot, 2); return false; }
      double steps = lot / step;
      if(MathAbs(steps - MathRound(steps)) > 1e-6) { reason = "BAD STEP " + DoubleToString(step, 2); return false; }
      reason = "OK";
      return true;
   }
};

class CMarketScanner
{
private:
   SInstrumentState m_state[];
   int  m_minBars;
   int  m_staleSeconds;
   bool m_logBars;
   int  m_historyBars;
   int  m_window;
   CSignalEngine m_signals;
   SSignal m_new[];
   bool    m_hasNew[];

   double StopEntry(const SSignal &s, const int i)
   {
      double buffer = m_state[i].cfg.entryBufferPoints;
      if(buffer < 0.0) return 0.0;
      double spread = s.direction > 0 ? s.spread * m_state[i].point : 0.0;
      return s.level + s.direction * buffer * m_state[i].point + spread;
   }

   void Record(const string file, const SSignal &s, const int i, CTradeLogger &logger)
   {
      double entry = StopEntry(s, i);
      string symbol = m_state[i].cfg.symbol;
      string side = s.direction > 0 ? "BUY" : "SELL";
      string stamp = TimeToString(s.barTime, TIME_DATE|TIME_MINUTES);
      logger.Signal(file, symbol + "|" + side + "|" + s.setup + "|" + stamp + "," + symbol + "," + side + "," +
                    s.setup + "," + stamp + "," + DoubleToString(s.level, m_state[i].digits) + "," +
                    (entry > 0.0 ? DoubleToString(entry, m_state[i].digits) : "SPREAD BUFFER"));
   }

   void Mark(const SSignal &s)
   {
      string id = "MAT_sig_" + IntegerToString((long)s.barTime);
      ENUM_OBJECT type = s.direction > 0 ? OBJ_ARROW_BUY : OBJ_ARROW_SELL;
      if(ObjectFind(0, id) < 0) ObjectCreate(0, id, type, 0, s.barTime, s.level);
      ObjectSetString(0, id, OBJPROP_TOOLTIP, (s.direction > 0 ? "BUY " : "SELL ") + s.setup);
   }

   double Tolerance(const int i)
   {
      return MathMax(0.0, m_state[i].cfg.touchTolerancePoints) * m_state[i].point;
   }

   void Replay(const int i, CAMAEngine &ama, CTradeLogger &logger)
   {
      string symbol = m_state[i].cfg.symbol;
      int count = (int)MathMin(m_historyBars, Bars(symbol, g_signalTF) - 1);
      MqlRates rates[];
      double values[];
      if(!ama.ReadSeries(symbol, m_state[i].amaHandle, count, rates, values)) return;
      string name = symbol;
      StringReplace(name, ".", "_");
      string file = "history_signals_" + name + ".csv";
      FileDelete("MT5AutoTrader\\" + file);
      int found = 0;
      for(int k = 1; k < count; k++)
      {
         SSignal s;
         if(!m_signals.Detect(rates, values, k, Tolerance(i), s)) continue;
         Record(file, s, i, logger);
         if(symbol == _Symbol) Mark(s);
         found++;
      }
      m_state[i].historyDone = true;
      logger.Event("INFO", symbol, "History replay: " + IntegerToString(found) + " signals in " +
                   IntegerToString(count) + " bars");
   }

   void Live(const int i, CAMAEngine &ama, CTradeLogger &logger)
   {
      MqlRates rates[];
      double values[];
      if(!ama.ReadSeries(m_state[i].cfg.symbol, m_state[i].amaHandle, m_window, rates, values)) return;
      SSignal s;
      if(!m_signals.Detect(rates, values, m_window - 1, Tolerance(i), s)) return;
      double entry = StopEntry(s, i);
      string text = (s.direction > 0 ? "BUY " : "SELL ") + s.setup + " " + TimeToString(s.barTime, TIME_MINUTES);
      m_state[i].lastSignal = text;
      m_new[i] = s;
      m_hasNew[i] = true;
      Record("signals.csv", s, i, logger);
      logger.Event("SIGNAL", m_state[i].cfg.symbol, text + (entry > 0.0 ?
                   " stop entry " + DoubleToString(entry, m_state[i].digits) : " (blank buffer: spread is used)"));
      if(m_state[i].cfg.symbol == _Symbol) Mark(s);
   }

   void SetStatus(const int i, const string status, CTradeLogger &logger)
   {
      if(m_state[i].status == status) return;
      m_state[i].status = status;
      logger.Event("STATUS", m_state[i].cfg.symbol, status);
   }

   bool Prepare(const int i, CMarketDataEngine &data, CAMAEngine &ama, CLotSizeManager &lots, CTradeLogger &logger)
   {
      string symbol = m_state[i].cfg.symbol;
      if(!m_state[i].symbolValid)
      {
         int digits = 0;
         double point = 0.0;
         string reason = "";
         if(!data.ValidateSymbol(symbol, digits, point, reason))
         {
            SetStatus(i, "INVALID SYMBOL: " + reason, logger);
            return false;
         }
         m_state[i].symbolValid = true;
         m_state[i].digits = digits;
         m_state[i].point = point;
         logger.Event("SPEC", symbol, data.SpecificationText(symbol));
         string lotReason = "";
         lots.Validate(symbol, m_state[i].cfg.lot, lotReason);
         if(g_autoLot) lotReason = "AUTO";
         m_state[i].lotStatus = lotReason;
         logger.Event("LOT", symbol, "configured lot check: " + lotReason);
      }
      if(m_state[i].amaHandle == INVALID_HANDLE)
      {
         m_state[i].amaHandle = ama.CreateNative(symbol);
         if(m_state[i].amaHandle == INVALID_HANDLE)
         {
            SetStatus(i, "AMA HANDLE FAILED " + IntegerToString(GetLastError()), logger);
            return false;
         }
         m_state[i].refHandle = ama.CreateReference(symbol);
         if(m_state[i].refHandle == INVALID_HANDLE)
         {
            m_state[i].amaCheck = CHECK_UNAVAILABLE;
            logger.Event("INFO", symbol, "no reference indicator loaded (AMA chk shows NO REF)");
         }
      }
      return true;
   }

public:
   void Init(SInstrumentConfig &list[], CMarketDataEngine &data, CAMAEngine &ama, CLotSizeManager &lots,
             CTradeLogger &logger, const int minBars, const int staleSeconds, const bool logBars,
             const int trendCandles, const bool entryFromClose, const int historyBars)
   {
      m_minBars = minBars;
      m_staleSeconds = staleSeconds;
      m_logBars = logBars;
      m_historyBars = historyBars;
      m_window = trendCandles + 64;
      m_signals.Init(trendCandles, entryFromClose);
      ArrayResize(m_state, ArraySize(list));
      ArrayResize(m_new, ArraySize(list));
      ArrayResize(m_hasNew, ArraySize(list));
      for(int i = 0; i < ArraySize(list); i++)
      {
         ZeroMemory(m_state[i]);
         m_hasNew[i] = false;
         m_state[i].cfg = list[i];
         m_state[i].amaHandle = INVALID_HANDLE;
         m_state[i].refHandle = INVALID_HANDLE;
         m_state[i].relation = REL_UNKNOWN;
         m_state[i].amaCheck = CHECK_PENDING;
         m_state[i].lotStatus = "-";
         m_state[i].lastSignal = "-";
         if(list[i].enabled) Prepare(i, data, ama, lots, logger);
         else SetStatus(i, "DISABLED", logger);
      }
   }

   void Scan(CMarketDataEngine &data, CAMAEngine &ama, CLotSizeManager &lots, CTradeLogger &logger)
   {
      for(int i = 0; i < ArraySize(m_state); i++)
      {
         if(!m_state[i].cfg.enabled || !Prepare(i, data, ama, lots, logger)) continue;
         string symbol = m_state[i].cfg.symbol;

         double bid = 0.0, ask = 0.0;
         datetime tickTime = 0;
         if(!data.ReadQuote(symbol, bid, ask, tickTime))
         {
            SetStatus(i, "WAITING FOR QUOTE", logger);
            continue;
         }
         m_state[i].bid = bid;
         m_state[i].ask = ask;
         m_state[i].tickTime = tickTime;
         m_state[i].spreadPoints = MathRound((ask - bid) / m_state[i].point);

         datetime open30 = iTime(symbol, TargetBase(), 0);
         if(open30 > 0 && open30 != m_state[i].lastM30Open)
         {
            MqlRates last[];
            if(TargetBars(symbol, 1, last) == 1)
            {
               m_state[i].m30 = last[0];
               m_state[i].hasM30 = true;
               m_state[i].lastM30Open = open30;
            }
         }

         if(Bars(symbol, g_signalTF) < m_minBars)
         {
            datetime request[];
            CopyTime(symbol, g_signalTF, 0, m_minBars, request);
            SetStatus(i, "LOADING HISTORY", logger);
            continue;
         }

         datetime open1 = iTime(symbol, g_signalTF, 0);
         if(open1 > 0 && open1 != m_state[i].lastM1Open)
         {
            MqlRates bar1;
            double value = 0.0;
            if(ama.ReadClosed(symbol, m_state[i].amaHandle, bar1, value))
            {
               m_state[i].m1 = bar1;
               m_state[i].ama = value;
               m_state[i].hasM1 = true;
               m_state[i].relation = ama.Relation(bar1, value);
               m_state[i].lastM1Open = open1;

               double diff = 0.0;
               ENUM_AMA_CHECK result = ama.Compare(symbol, m_state[i].amaHandle, m_state[i].refHandle,
                                                   m_state[i].point, diff);
               if(result != m_state[i].amaCheck)
                  logger.Event(result == CHECK_MISMATCH ? "ERROR" : "INFO", symbol,
                               "AMA check " + CheckText(result) + " maxDiffPoints=" + DoubleToString(diff, 4));
               m_state[i].amaCheck = result;
               m_state[i].amaMaxDiffPoints = diff;

               if(result != CHECK_MISMATCH && m_state[i].historyDone) Live(i, ama, logger);

               if(m_logBars)
                  logger.Bar(symbol, m_state[i].digits, bar1, value, RelationText(m_state[i].relation),
                             m_state[i].spreadPoints);
            }
         }

         if(m_state[i].hasM1 && !m_state[i].historyDone && m_state[i].amaCheck != CHECK_MISMATCH)
            Replay(i, ama, logger);

         if(!m_state[i].hasM1 || !m_state[i].hasM30)
            SetStatus(i, "WAITING FOR DATA", logger);
         else if(TimeTradeServer() - tickTime > m_staleSeconds)
            SetStatus(i, "STALE / MARKET CLOSED", logger);
         else if(m_state[i].cfg.maxSpreadPoints >= 0.0 && m_state[i].spreadPoints > m_state[i].cfg.maxSpreadPoints)
            SetStatus(i, "SPREAD TOO HIGH", logger);
         else
            SetStatus(i, "READING OK", logger);
      }
   }

   int Count() { return ArraySize(m_state); }

   bool TakeSignal(const int i, SSignal &out)
   {
      if(i < 0 || i >= ArraySize(m_hasNew) || !m_hasNew[i]) return false;
      out = m_new[i];
      m_hasNew[i] = false;
      return true;
   }

   bool Get(const int i, SInstrumentState &out)
   {
      if(i < 0 || i >= ArraySize(m_state)) return false;
      out = m_state[i];
      return true;
   }

   void Release(CAMAEngine &ama)
   {
      for(int i = 0; i < ArraySize(m_state); i++)
      {
         ama.Release(m_state[i].amaHandle);
         ama.Release(m_state[i].refHandle);
         m_state[i].amaHandle = INVALID_HANDLE;
         m_state[i].refHandle = INVALID_HANDLE;
      }
   }
};

bool IsPivot(const MqlRates &rates[], const int k, const int left, const int right, const int side)
{
   if(k - left < 0 || k + right >= ArraySize(rates)) return false;
   double price = side > 0 ? rates[k].high : rates[k].low;
   for(int j = 1; j <= left; j++)
      if(side * (price - (side > 0 ? rates[k-j].high : rates[k-j].low)) <= 0.0) return false;
   for(int j = 1; j <= right; j++)
      if(side * (price - (side > 0 ? rates[k+j].high : rates[k+j].low)) < 0.0) return false;
   return true;
}

double StopSwing(const MqlRates &rates[], const int d, const double entry, const int left, const int right)
{
   int side = -d;
   for(int k = ArraySize(rates) - 1 - right; k >= left; k--)
   {
      if(!IsPivot(rates, k, left, right, side)) continue;
      double price = side > 0 ? rates[k].high : rates[k].low;
      if(side * (price - entry) > 0.0) return price;
   }
   return 0.0;
}

double WickMiddle(const MqlRates &bar, const int side)
{
   double body = side > 0 ? MathMax(bar.open, bar.close) : MathMin(bar.open, bar.close);
   double tip = side > 0 ? bar.high : bar.low;
   if(side * (tip - body) > 0.0) return (tip + body) / 2.0;
   return (bar.open + bar.close) / 2.0;
}

int StructureTargets(const MqlRates &rates[], const int d, const double entry, const int left, const int right,
                     double &targets[], const bool patternOnly)
{
   int pivots[];
   int n = 0;
   for(int k = left; k + right < ArraySize(rates); k++)
   {
      if(!IsPivot(rates, k, left, right, d)) continue;
      ArrayResize(pivots, n + 1);
      pivots[n++] = k;
   }
   int count = 0;
   ArrayResize(targets, 0);
   for(int j = 0; j < n; j++)
   {
      if(patternOnly && (j == 0 || j + 1 == n)) continue;
      if(patternOnly)
      {
         double prev = d > 0 ? rates[pivots[j-1]].high : rates[pivots[j-1]].low;
         double mid  = d > 0 ? rates[pivots[j]].high   : rates[pivots[j]].low;
         double next = d > 0 ? rates[pivots[j+1]].high : rates[pivots[j+1]].low;
         if(d * (mid - prev) <= 0.0 || d * (mid - next) <= 0.0) continue;
      }
      double target = WickMiddle(rates[pivots[j]], d);
      if(d * (target - entry) <= 0.0) continue;
      ArrayResize(targets, count + 1);
      int at = count;
      while(at > 0 && d * (targets[at-1] - target) > 0.0) { targets[at] = targets[at-1]; at--; }
      targets[at] = target;
      count++;
   }
   return count;
}

double RewardRisk(const double entry, const double stop, const double target)
{
   double risk = MathAbs(entry - stop);
   return risk > 0.0 ? MathAbs(target - entry) / risk : 0.0;
}

double SelectTarget(const double &targets[], const double entry, const double stop, const double minRR)
{
   int n = ArraySize(targets);
   for(int i = 0; i < n; i++)
      if(RewardRisk(entry, stop, targets[i]) >= minRR - 0.000001) return targets[i];
   return n > 0 ? targets[n-1] : 0.0;
}

double FinalTarget(const double entry, const double stop, const double structure, const double minRR,
                   const double fallbackRR)
{
   if(structure > 0.0 && RewardRisk(entry, stop, structure) >= minRR - 0.000001) return structure;
   return entry + (entry - stop) * fallbackRR;
}

double BreakEvenPrice(const int d, const double entry, const double cost, const double cushion)
{
   return entry + d * (cost + cushion);
}

double RiskLot(const double targetMoney, const double capMoney, const double lossPerLot, const double minLot,
               const double step, const double maxLot, const bool allowMinOver)
{
   if(targetMoney <= 0.0 || capMoney <= 0.0 || lossPerLot <= 0.0 || minLot <= 0.0 || step <= 0.0) return 0.0;
   double lot = MathFloor(targetMoney / lossPerLot / step + 0.000001) * step;
   double higher = lot + step;
   if(higher * lossPerLot <= capMoney + 0.000001 && higher * lossPerLot - targetMoney < targetMoney - lot * lossPerLot)
      lot = higher;
   if(lot < minLot - 0.000001)
   {
      if(minLot * lossPerLot > capMoney + 0.000001 && !allowMinOver) return 0.0;
      lot = minLot;
   }
   if(lot > maxLot) lot = MathFloor(maxLot / step + 0.000001) * step;
   return lot;
}

double MarginLot(const double riskLot, const double room, const double marginPerLot, const double minLot,
                 const double step)
{
   if(riskLot <= 0.0 || room <= 0.0 || marginPerLot <= 0.0 || step <= 0.0) return 0.0;
   double lot = MathMin(riskLot, MathFloor(room / marginPerLot / step + 0.000001) * step);
   return lot < minLot - 0.000001 ? 0.0 : lot;
}

int TrailWaitSeconds(const int requests)
{
   return requests < 500 ? 0 : (requests < 1000 ? 10 : 60);
}

bool LossLimitHit(const double baseline, const double equity, const double capital, const double pct)
{
   return capital > 0.0 && pct > 0.0 && baseline - equity >= capital * pct / 100.0 - 0.000001;
}

double DesiredStop(const int d, const double initial, const double entry, const bool breakEven, const double opposite,
                   const double trail = 0.0)
{
   double stop = initial;
   if(breakEven && (stop <= 0.0 || d * (entry - stop) > 0.0)) stop = entry;
   if(trail > 0.0 && (stop <= 0.0 || d * (trail - stop) > 0.0)) stop = trail;
   if(opposite > 0.0 && (stop <= 0.0 || d * (opposite - stop) > 0.0)) stop = opposite;
   return stop;
}

double TrailStop(const double entry, const double price, const double keep)
{
   return entry + (price - entry) * keep;
}

double DayStopAmount(const double typed, const double capital, const double capPct)
{
   double cap = capital * capPct / 100.0;
   if(capital <= 0.0) return typed;
   return typed > 0.0 && typed < cap ? typed : cap;
}

bool TwoClosedAcross(const int d, const double prevClose, const double prevAma,
                     const double lastClose, const double lastAma)
{
   return d * (prevClose - prevAma) < 0.0 && d * (lastClose - lastAma) < 0.0;
}

bool BreakEvenReached(const int d, const double entry, const double target, const double price, const double pct)
{
   if(pct <= 0.0 || target <= 0.0 || d * (target - entry) <= 0.0) return false;
   return d * (price - entry) >= d * (target - entry) * pct / 100.0 - 0.000001;
}

double PartialVolume(const double volume, const double pct, const double minLot, const double step)
{
   if(step <= 0.0 || pct <= 0.0 || pct >= 100.0) return 0.0;
   double part = MathCeil(volume * pct / 100.0 / step - 0.000001) * step;
   if(part < minLot - 0.000001 || volume - part < minLot - 0.000001) return 0.0;
   return part;
}

class CDailyLossProtection
{
private:
   string m_file;
   int    m_day;
   long   m_login;

   int Today()
   {
      MqlDateTime t;
      TimeToStruct(TimeTradeServer(), t);
      return t.year * 10000 + t.mon * 100 + t.day;
   }

   double StartBalance()
   {
      MqlDateTime t;
      TimeToStruct(TimeTradeServer(), t);
      t.hour = 0; t.min = 0; t.sec = 0;
      double net = 0.0;
      if(HistorySelect(StructToTime(t), TimeTradeServer() + 60))
         for(int i = 0; i < HistoryDealsTotal(); i++)
         {
            ulong deal = HistoryDealGetTicket(i);
            long type = HistoryDealGetInteger(deal, DEAL_TYPE);
            if(type != DEAL_TYPE_BUY && type != DEAL_TYPE_SELL) continue;
            net += HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_SWAP) +
                   HistoryDealGetDouble(deal, DEAL_COMMISSION);
         }
      return AccountInfoDouble(ACCOUNT_BALANCE) - net;
   }

   void Save()
   {
      int h = FileOpen(m_file, FILE_WRITE|FILE_TXT|FILE_ANSI);
      if(h == INVALID_HANDLE) { Print("MAT: cannot save daily state, error ", GetLastError()); return; }
      FileWriteString(h, IntegerToString(m_day) + ";" + DoubleToString(Baseline, 2) + ";" + (Locked ? "1" : "0") + "\r\n");
      FileClose(h);
   }

public:
   double Baseline;
   bool   Locked;

   double ClosedToday() { return AccountInfoDouble(ACCOUNT_BALANCE) - StartBalance(); }

   void Init()
   {
      m_login = AccountInfoInteger(ACCOUNT_LOGIN);
      m_file = "MT5AutoTrader\\daily_" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) +
               (MQLInfoInteger(MQL_TESTER) ? "_tester" : "") + ".txt";
      m_day = 0;
      Baseline = 0.0;
      Locked = false;
      if(MQLInfoInteger(MQL_TESTER) || !FileIsExist(m_file)) return;
      int h = FileOpen(m_file, FILE_READ|FILE_TXT|FILE_ANSI);
      if(h == INVALID_HANDLE) return;
      string part[];
      if(StringSplit(FileReadString(h), ';', part) == 3)
      {
         m_day = (int)StringToInteger(part[0]);
         Baseline = StringToDouble(part[1]);
         Locked = (part[2] == "1");
      }
      FileClose(h);
   }

   void Roll()
   {

      if(AccountInfoInteger(ACCOUNT_LOGIN) != m_login) Init();
      if(!MQLInfoInteger(MQL_TESTER) && !TerminalInfoInteger(TERMINAL_CONNECTED)) return;
      int today = Today();
      if(today == m_day || AccountInfoDouble(ACCOUNT_EQUITY) <= 0.0) return;
      m_day = today;
      Baseline = MathMax(AccountInfoDouble(ACCOUNT_EQUITY), StartBalance());
      Locked = false;
      Save();
   }

   void Lock()
   {
      Locked = true;
      Save();
   }
};

#define KCB_NEWS_FILE "KakaCrackerBushmaster\\news.csv"

struct SNewsWindow
{
   datetime from, to;
   string   symbols;
};

class CNewsSchedule
{
public:
   SNewsWindow w[];

   void Load()
   {
      ArrayResize(w, 0);
      int f = FileOpen(KCB_NEWS_FILE, FILE_READ|FILE_TXT|FILE_ANSI|FILE_COMMON);
      if(f == INVALID_HANDLE) return;
      while(!FileIsEnding(f))
      {
         string p[];
         if(StringSplit(FileReadString(f), ',', p) != 3) continue;
         Push((datetime)StringToInteger(p[0]), (datetime)StringToInteger(p[1]), p[2]);
      }
      FileClose(f);
   }

   void Save()
   {
      FolderCreate("KakaCrackerBushmaster", FILE_COMMON);
      int f = FileOpen(KCB_NEWS_FILE, FILE_WRITE|FILE_TXT|FILE_ANSI|FILE_COMMON);
      if(f == INVALID_HANDLE) { Alert("News times could not be saved, error ", GetLastError()); return; }
      for(int i = 0; i < ArraySize(w); i++)
         FileWriteString(f, IntegerToString((long)w[i].from) + "," + IntegerToString((long)w[i].to) + "," + w[i].symbols + "\r\n");
      FileClose(f);
   }

   void Push(const datetime from, const datetime to, const string symbols)
   {
      int n = ArraySize(w);
      ArrayResize(w, n + 1);
      while(n > 0 && w[n - 1].from > from) { w[n] = w[n - 1]; n--; }
      w[n].from = from;
      w[n].to = to;
      w[n].symbols = symbols;
   }

   void Remove(const int i)
   {
      if(i < 0 || i >= ArraySize(w)) return;
      for(int k = i; k < ArraySize(w) - 1; k++) w[k] = w[k + 1];
      ArrayResize(w, ArraySize(w) - 1);
      Save();
   }

   void Purge()
   {
      datetime server = TimeTradeServer();
      if(server <= 0 || !TerminalInfoInteger(TERMINAL_CONNECTED)) return;
      MqlDateTime t;
      TimeToStruct(server, t);
      long lastClose = (long)server - ((t.day_of_week + 1) % 7) * 86400 - (t.hour * 3600 + t.min * 60 + t.sec);
      long offset = (long)MathRound((double)(TimeLocal() - server) / 900.0) * 900;
      bool changed = false;
      for(int i = ArraySize(w) - 1; i >= 0; i--)
         if((long)w[i].to <= lastClose + offset) { Remove(i); changed = true; }
   }

   datetime BlockedUntil(const string symbol)
   {
      datetime now = TimeLocal(), until = 0;
      for(int i = 0; i < ArraySize(w); i++)
         if(now >= w[i].from && now < w[i].to && w[i].to > until &&
            (w[i].symbols == "ALL" || StringFind(w[i].symbols, "|" + symbol + "|") >= 0)) until = w[i].to;
      return until;
   }
};

CNewsSchedule g_news;

#define MAT_TARGET_PREFIX "MATTARGET_"

struct STradeSettings
{
   bool               testerTrade;
   double             autoBuffer;
   long               magic;
   int                maxPositions;
   int                maxTotal;
   double             marginEntryPct;
   double             marginHardPct;
   double             capital;
   double             dailyLossPct;
   double             extraDailyPct;
   double             overallPct;
   double             floatingPct;
   int                m1Left;
   int                m1Right;
   int                m30Left;
   int                m30Right;
   int                m30Bars;
   double             minRR;
   bool               patternOnly;
   double             fallbackRR;
   double             trailKeepPct;
   int                openDelayMin;
   bool               autoLot;
   double             riskPct;
   double             maxRiskPct;
   double             commissionPerLot;
   bool               minLotOverCap;
   bool               manageManual;
   bool               firstOrderWins;
   int                maxTrades;
   int                maxRequests;
   int                hardRequests;
   int                expiryBars;
   int                sessionStart;
   int                sessionEnd;
   int                deviation;
   double             breakEvenPct;
   double             targetClosePct;
};

struct SPlanState
{
   bool     waiting;
   SSignal  signal;
   datetime created;
   datetime lastBar;
   datetime retryAt;
   datetime stopRetryAt;
   datetime closeRetryAt;
   datetime placeRetryAt;
   string   note;
};

class CTradeManager
{
private:
   STradeSettings       m_set;
   CDailyLossProtection m_daily;
   SPlanState           m_plan[];
   bool                 m_paused;
   bool                 m_dayStopLogged;
   long                 m_armed;
   uint                 m_retcode;
   datetime             m_failedAt;
   datetime             m_newsRetry;
   long                 m_guardSince;

   string Flag(const string name) { return "MAT_" + IntegerToString(m_set.magic) + "_" + name; }

   string Login() { return IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)); }
   string PauseName() { return Flag("paused_" + Login()); }

   void Note(const int i, const string symbol, const string text, CTradeLogger &logger, const string level)
   {
      if(m_plan[i].note == text) return;
      m_plan[i].note = text;
      logger.Event(level, symbol, text);
   }

   string CapitalName() { return Flag("capital_" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN))); }

   bool Live() { return AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_REAL; }

   string Precheck()
   {
      bool tester = (bool)MQLInfoInteger(MQL_TESTER);
      if(!tester && (!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED)))
         return "turn Algo Trading ON (top toolbar)";
      if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) || !AccountInfoInteger(ACCOUNT_TRADE_EXPERT))
         return "broker does not allow EA trading";
      return "";
   }

   string Blocker()
   {
      bool armed = MQLInfoInteger(MQL_TESTER) ? m_set.testerTrade : m_armed == AccountInfoInteger(ACCOUNT_LOGIN);
      if(!armed) return "OFF - press START TRADING";
      if(Capital() <= 0.0) return "initial capital unknown";
      return Precheck();
   }

   bool Hedging() { return AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING; }

   double Normalize(const string symbol, const double price)
   {
      double tick = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
      int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
      return NormalizeDouble(tick > 0.0 ? MathRound(price / tick) * tick : price, digits);
   }

   string RequestName()
   {
      return Flag("req_" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) + "_" +
                  IntegerToString((long)TimeTradeServer() / 86400));
   }

   bool Send(MqlTradeRequest &request, const string what, CTradeLogger &logger)
   {

      if(Requests() >= m_set.hardRequests && TimeTradeServer() < m_failedAt + 30) return false;
      GlobalVariableSet(RequestName(), Requests() + 1);
      MqlTradeResult result;
      ZeroMemory(result);
      ResetLastError();
      bool sent = OrderSend(request, result);
      m_retcode = result.retcode;
      bool ok = sent && (result.retcode == TRADE_RETCODE_DONE || result.retcode == TRADE_RETCODE_PLACED ||
                         result.retcode == TRADE_RETCODE_DONE_PARTIAL);
      if(!ok) m_failedAt = TimeTradeServer();
      logger.Event(ok ? "TRADE" : "ERROR", request.symbol, what + (ok ? " done" : " FAILED") + " retcode=" +
                   IntegerToString(result.retcode) + " " + result.comment + " error=" + IntegerToString(GetLastError()));
      return ok;
   }

   bool Cancel(const ulong ticket, const string symbol, const string why, CTradeLogger &logger)
   {
      MqlTradeRequest request;
      ZeroMemory(request);
      request.action = TRADE_ACTION_REMOVE;
      request.order = ticket;
      request.symbol = symbol;
      return Send(request, "cancel pending (" + why + ")", logger);
   }

   ENUM_ORDER_TYPE_FILLING MarketFilling(const string symbol)
   {
      long filling = SymbolInfoInteger(symbol, SYMBOL_FILLING_MODE);
      if((filling & SYMBOL_FILLING_FOK) != 0) return ORDER_FILLING_FOK;
      if((filling & SYMBOL_FILLING_IOC) != 0) return ORDER_FILLING_IOC;
      return ORDER_FILLING_RETURN;
   }

   bool Close(const ulong ticket, const double volume, const string why, CTradeLogger &logger)
   {
      if(!PositionSelectByTicket(ticket)) return true;
      string symbol = PositionGetString(POSITION_SYMBOL);
      bool buy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY;
      MqlTradeRequest request;
      ZeroMemory(request);
      request.action = TRADE_ACTION_DEAL;
      request.position = ticket;
      request.symbol = symbol;
      request.magic = m_set.magic;
      request.volume = volume > 0.0 ? volume : PositionGetDouble(POSITION_VOLUME);
      request.type = buy ? ORDER_TYPE_SELL : ORDER_TYPE_BUY;
      request.price = SymbolInfoDouble(symbol, buy ? SYMBOL_BID : SYMBOL_ASK);
      request.deviation = m_set.deviation;
      request.type_filling = MarketFilling(symbol);
      return Send(request, "close position (" + why + ")", logger);
   }

   int OrderDirection(const long type)
   {
      if(type == ORDER_TYPE_BUY || type == ORDER_TYPE_BUY_LIMIT || type == ORDER_TYPE_BUY_STOP ||
         type == ORDER_TYPE_BUY_STOP_LIMIT) return 1;
      return -1;
   }

   void CancelOwn(const string symbol, const int direction, const string why, CTradeLogger &logger)
   {
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_MAGIC) != m_set.magic) continue;
         string name = OrderGetString(ORDER_SYMBOL);
         if(symbol != "" && name != symbol) continue;
         if(direction != 0 && OrderDirection(OrderGetInteger(ORDER_TYPE)) != direction) continue;
         Cancel(ticket, name, why, logger);
      }
   }

   void CloseOwn(const string symbol, const int direction, const string why, CTradeLogger &logger)
   {
      for(int k = PositionsTotal() - 1; k >= 0; k--)
      {
         ulong ticket = PositionGetTicket(k);
         if(ticket == 0 || PositionGetInteger(POSITION_MAGIC) != m_set.magic) continue;
         if(symbol != "" && PositionGetString(POSITION_SYMBOL) != symbol) continue;
         int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
         if(direction != 0 && d != direction) continue;
         Close(ticket, 0.0, why, logger);
      }
   }

   bool IsLimit(const long type) { return type == ORDER_TYPE_BUY_LIMIT || type == ORDER_TYPE_SELL_LIMIT; }

   void CancelLimits(const string symbol, const int direction, CTradeLogger &logger)
   {
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_MAGIC) != m_set.magic || OrderGetString(ORDER_SYMBOL) != symbol) continue;
         long type = OrderGetInteger(ORDER_TYPE);
         if(IsLimit(type) && OrderDirection(type) == direction) Cancel(ticket, symbol, "newer signal", logger);
      }
   }

   double PendingPrice(const string symbol, const int direction, const bool stopsOnly = false)
   {
      for(int k = 0; k < OrdersTotal(); k++)
      {
         if(OrderGetTicket(k) == 0 || OrderGetInteger(ORDER_MAGIC) != m_set.magic) continue;
         if(stopsOnly && IsLimit(OrderGetInteger(ORDER_TYPE))) continue;
         if(OrderGetString(ORDER_SYMBOL) == symbol && OrderDirection(OrderGetInteger(ORDER_TYPE)) == direction)
            return OrderGetDouble(ORDER_PRICE_OPEN);
      }
      return 0.0;
   }

   ulong NewestTicket(const string symbol, const int direction)
   {
      long latest = 0;
      ulong found = 0;
      for(int k = 0; k < PositionsTotal(); k++)
      {
         ulong ticket = PositionGetTicket(k);
         if(ticket == 0 || PositionGetInteger(POSITION_MAGIC) != m_set.magic ||
            PositionGetString(POSITION_SYMBOL) != symbol) continue;
         if((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1) != direction) continue;
         if(PositionGetInteger(POSITION_TIME_MSC) <= latest) continue;
         latest = PositionGetInteger(POSITION_TIME_MSC);
         found = ticket;
      }
      return found;
   }

   bool PriceMoved(const uint code)
   {
      return code == TRADE_RETCODE_INVALID_PRICE || code == TRADE_RETCODE_REQUOTE ||
             code == TRADE_RETCODE_PRICE_CHANGED || code == TRADE_RETCODE_PRICE_OFF;
   }

   string VirtualName(const string symbol, const int side) { return Flag("vrev_" + Login() + "_" + symbol + (side > 0 ? "_B" : "_S")); }
   string VirtualTime(const string symbol, const int side) { return Flag("vrevt_" + Login() + "_" + symbol + (side > 0 ? "_B" : "_S")); }

   void SetVirtual(const string symbol, const int side, const double price, const datetime when)
   {
      GlobalVariableSet(VirtualName(symbol, side), price);
      GlobalVariableSet(VirtualTime(symbol, side), (double)when);
   }

   void ClearVirtual(const string symbol, const int side)
   {
      GlobalVariableDel(VirtualName(symbol, side));
      GlobalVariableDel(VirtualTime(symbol, side));
   }

   double VirtualPrice(const string symbol, const int side)
   {
      return GlobalVariableCheck(VirtualName(symbol, side)) ? GlobalVariableGet(VirtualName(symbol, side)) : 0.0;
   }

   bool IsAdd(const string symbol, const int direction) { return Hedging() && AllReachedTarget(symbol, direction); }

   void CancelNewOrders(const string symbol, CTradeLogger &logger)
   {
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_MAGIC) != m_set.magic || OrderGetString(ORDER_SYMBOL) != symbol) continue;
         long type = OrderGetInteger(ORDER_TYPE);
         int d = OrderDirection(type);
         double price = OrderGetDouble(ORDER_PRICE_OPEN);
         datetime when = (datetime)OrderGetInteger(ORDER_TIME_SETUP);
         if(IsAdd(symbol, d)) continue;
         if(Cancel(ticket, symbol, "daily stop reached", logger) && !IsLimit(type) && Exposure(symbol, -d, true) > 0)
            SetVirtual(symbol, d, price, when);
      }
   }

   bool MarketSettled(const string symbol, string &from_text)
   {
      MqlDateTime t;
      TimeToStruct(TimeTradeServer(), t);
      datetime from = 0, to = 0;
      if(!SymbolInfoSessionTrade(symbol, (ENUM_DAY_OF_WEEK)t.day_of_week, 0, from, to)) return true;
      long start = (long)from + m_set.openDelayMin * 60;
      from_text = StringFormat("%02d:%02d", (int)(start / 3600), (int)(start % 3600 / 60));
      return t.hour * 3600 + t.min * 60 + t.sec >= start;
   }

   double CostCoveringPrice(const string symbol, const int d, const double entry, const long position)
   {
      double charges = 0.0, volume = 0.0;
      if(HistorySelectByPosition(position))
         for(int k = 0; k < HistoryDealsTotal(); k++)
         {
            ulong deal = HistoryDealGetTicket(k);
            if(HistoryDealGetInteger(deal, DEAL_ENTRY) != DEAL_ENTRY_IN) continue;
            charges += HistoryDealGetDouble(deal, DEAL_COMMISSION) + HistoryDealGetDouble(deal, DEAL_FEE);
            volume += HistoryDealGetDouble(deal, DEAL_VOLUME);
         }
      double move = 1000.0 * SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
      double money = 0.0, cost = 0.0;
      if(volume > 0.0 && charges < 0.0 &&
         OrderCalcProfit(d > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, symbol, volume, entry, entry + d * move, money) &&
         money > 0.0)
         cost = -charges * move / money;
      double spread = SymbolInfoDouble(symbol, SYMBOL_ASK) - SymbolInfoDouble(symbol, SYMBOL_BID);

      return Normalize(symbol, BreakEvenPrice(d, entry, cost, spread) + d * SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE));
   }

   string FitMargin(const string symbol, const int d, const double entry, double &lot, double &margin, double &used)
   {
      margin = MarginFor(symbol, d, lot, entry);
      used = margin < 0.0 ? -1.0 : ProjectedMargin(margin);
      if(used < 0.0) return "margin cannot be calculated";
      if(used <= m_set.marginEntryPct) return "";
      double now = ProjectedMargin(0.0);
      double room = (m_set.marginEntryPct - now) / 100.0 * AccountInfoDouble(ACCOUNT_EQUITY);
      double step = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);
      double minLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
      double fit = NormalizeDouble(MarginLot(lot, room, margin / lot, minLot, step), 8);

      for(int n = 0; n < 200 && fit >= minLot - 0.000001 && fit > 0.0; n++)
      {
         margin = MarginFor(symbol, d, fit, entry);
         used = margin < 0.0 ? -1.0 : ProjectedMargin(margin);
         if(used >= 0.0 && used <= m_set.marginEntryPct) { lot = fit; return ""; }
         fit = NormalizeDouble(fit - step, 8);
      }
      return "margin limit: even the minimum lot does not fit";
   }

   double CommissionPerLot(const string symbol)
   {
      double paid[2] = {0.0, 0.0}, volume[2] = {0.0, 0.0};
      if(HistorySelect(TimeTradeServer() - 30 * 86400, TimeTradeServer() + 60))
         for(int k = 0; k < HistoryDealsTotal(); k++)
         {
            ulong deal = HistoryDealGetTicket(k);
            if(HistoryDealGetString(deal, DEAL_SYMBOL) != symbol) continue;
            long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);
            if(entry != DEAL_ENTRY_IN && entry != DEAL_ENTRY_OUT) continue;
            int side = entry == DEAL_ENTRY_IN ? 0 : 1;
            paid[side] -= HistoryDealGetDouble(deal, DEAL_COMMISSION) + HistoryDealGetDouble(deal, DEAL_FEE);
            volume[side] += HistoryDealGetDouble(deal, DEAL_VOLUME);
         }
      if(volume[0] <= 0.0) return m_set.commissionPerLot;
      return paid[0] / volume[0] + (volume[1] > 0.0 ? paid[1] / volume[1] : 0.0);
   }

   double LossPerLot(const string symbol, const int d, const double entry, const double stop)
   {
      if(d * (entry - stop) <= 0.0) return 0.0;
      double size = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
      double value = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE_LOSS);
      double byTick = size > 0.0 && value > 0.0 ? MathAbs(entry - stop) / size * value : 0.0;
      double byBroker = 0.0;
      if(!OrderCalcProfit(d > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, symbol, 1.0, entry, stop, byBroker)) byBroker = 0.0;
      double loss = MathMax(byTick, -byBroker);
      return loss > 0.0 ? loss + CommissionPerLot(symbol) : 0.0;
   }

   void TrimToCap(const ulong ticket, const string symbol, CTradeLogger &logger)
   {
      if(!m_set.autoLot || !PositionSelectByTicket(ticket)) return;
      string flag = Flag("sized_" + IntegerToString(PositionGetInteger(POSITION_IDENTIFIER)));
      if(GlobalVariableCheck(flag) || StringFind(PositionGetString(POSITION_COMMENT), "KCBR ") != 0) return;
      int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
      double volume = PositionGetDouble(POSITION_VOLUME);
      double per = LossPerLot(symbol, d, PositionGetDouble(POSITION_PRICE_OPEN), PositionGetDouble(POSITION_SL));
      double cap = m_daily.Baseline * m_set.maxRiskPct / 100.0;
      if(per > 0.0 && cap > 0.0 && volume * per > cap + 0.01)
      {
         double step = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);
         double minLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
         double allowed = step > 0.0 ? MathFloor(cap / per / step + 0.000001) * step : 0.0;
         if(allowed >= minLot - 0.000001 && volume - allowed >= minLot - 0.000001)
         {
            if(!Close(ticket, NormalizeDouble(volume - allowed, 8), "fill raised risk above the cap", logger)) return;
         }
         else if(!m_set.minLotOverCap)
            logger.Event("WARN", symbol, "risk after fill " + DoubleToString(volume * per, 2) + " is above the cap");
      }
      GlobalVariableSet(flag, 1.0);
   }

   bool Managed()
   {
      long magic = PositionGetInteger(POSITION_MAGIC);
      return magic == m_set.magic || (m_set.manageManual && magic == 0);
   }

   void SetTarget(const string id, const double target)
   {
      if(GlobalVariableCheck(Flag("tgt_" + id)) && MathAbs(GlobalVariableGet(Flag("tgt_" + id)) - target) > 0.0000001)
         GlobalVariableDel(Flag("hit_" + id));
      GlobalVariableSet(Flag("tgt_" + id), target);
   }

   bool PrepareManual(const int i, const ulong ticket, const string symbol, CTradeLogger &logger)
   {
      int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
      string id = IntegerToString(PositionGetInteger(POSITION_IDENTIFIER));
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double stop = PositionGetDouble(POSITION_SL);
      double tp = PositionGetDouble(POSITION_TP);
      if(stop <= 0.0)
      {
         MqlRates m1[];
         if(CopyRates(symbol, g_signalTF, 1, 300, m1) < 20) return false;
         double swing = StopSwing(m1, d, entry, m_set.m1Left, m_set.m1Right);
         if(swing <= 0.0) return false;
         double bid = SymbolInfoDouble(symbol, SYMBOL_BID), ask = SymbolInfoDouble(symbol, SYMBOL_ASK);
         stop = Normalize(symbol, swing - d * (ask - bid) * (1.0 + m_set.autoBuffer));
         double level = SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(symbol, SYMBOL_POINT);
         if(d * ((d > 0 ? bid : ask) - stop) <= level) return false;
         MqlTradeRequest request;
         ZeroMemory(request);
         request.action = TRADE_ACTION_SLTP;
         request.position = ticket;
         request.symbol = symbol;
         request.sl = stop;
         request.tp = tp;
         if(!Send(request, "stop loss for manual trade", logger))
         {
            m_plan[i].stopRetryAt = TimeTradeServer() + 10;
            return false;
         }
      }
      if(m_set.targetClosePct > 0.0 && tp <= 0.0 && !GlobalVariableCheck(Flag("tgt_" + id)) && d * (entry - stop) > 0.0)
         SetTarget(id, Normalize(symbol, entry + (entry - stop) * m_set.fallbackRR));
      return PositionSelectByTicket(ticket);
   }

   bool HasManual(const string symbol)
   {
      for(int k = 0; k < PositionsTotal(); k++)
         if(PositionGetTicket(k) != 0 && PositionGetInteger(POSITION_MAGIC) == 0 &&
            PositionGetString(POSITION_SYMBOL) == symbol) return true;
      for(int k = 0; k < OrdersTotal(); k++)
         if(OrderGetTicket(k) != 0 && OrderGetInteger(ORDER_MAGIC) == 0 &&
            OrderGetString(ORDER_SYMBOL) == symbol) return true;
      return false;
   }

   bool OlderExists(const string symbol, const long when)
   {
      for(int k = 0; k < PositionsTotal(); k++)
      {
         if(PositionGetTicket(k) == 0 || PositionGetString(POSITION_SYMBOL) != symbol) continue;
         long magic = PositionGetInteger(POSITION_MAGIC);
         if((magic == 0 || magic == m_set.magic) && PositionGetInteger(POSITION_TIME_MSC) < when) return true;
      }
      for(int k = 0; k < OrdersTotal(); k++)
      {
         if(OrderGetTicket(k) == 0 || OrderGetString(ORDER_SYMBOL) != symbol) continue;
         long magic = OrderGetInteger(ORDER_MAGIC);
         if((magic == 0 || magic == m_set.magic) && OrderGetInteger(ORDER_TIME_SETUP_MSC) < when) return true;
      }
      return false;
   }

   void RejectLate(const int i, const string symbol, CTradeLogger &logger)
   {
      if(!m_set.firstOrderWins || !Hedging() || TimeTradeServer() < m_plan[i].closeRetryAt) return;
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_MAGIC) != 0 || OrderGetString(ORDER_SYMBOL) != symbol) continue;

         if(OrderGetInteger(ORDER_TYPE) < ORDER_TYPE_BUY_LIMIT) continue;
         long when = OrderGetInteger(ORDER_TIME_SETUP_MSC);
         if(when < m_guardSince || !OlderExists(symbol, when)) continue;
         m_plan[i].closeRetryAt = TimeTradeServer() + 2;
         Cancel(ticket, symbol, "rejected: an earlier order is running", logger);
      }
      for(int k = PositionsTotal() - 1; k >= 0; k--)
      {
         ulong ticket = PositionGetTicket(k);
         if(ticket == 0 || PositionGetInteger(POSITION_MAGIC) != 0 || PositionGetString(POSITION_SYMBOL) != symbol) continue;
         long when = PositionGetInteger(POSITION_TIME_MSC);
         double volume = PositionGetDouble(POSITION_VOLUME);
         if(when < m_guardSince || !OlderExists(symbol, when)) continue;
         m_plan[i].closeRetryAt = TimeTradeServer() + 2;
         if(Close(ticket, volume, "rejected: an earlier order is running", logger))
            Alert(symbol + ": your order was closed, the first order on this symbol is kept");
      }
   }

   void ManageStops(const int i, const string symbol, CTradeLogger &logger)
   {
      if(TimeTradeServer() < m_plan[i].stopRetryAt) return;
      double tick = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);

      if(Exposure(symbol, -1, true) == 0) ClearVirtual(symbol, 1);
      if(Exposure(symbol, 1, true) == 0) ClearVirtual(symbol, -1);

      ulong newestBuy = NewestTicket(symbol, 1);
      ulong newestSell = NewestTicket(symbol, -1);
      for(int k = PositionsTotal() - 1; k >= 0; k--)
      {
         ulong ticket = PositionGetTicket(k);
         if(ticket == 0 || !Managed() || PositionGetString(POSITION_SYMBOL) != symbol) continue;
         TrimToCap(ticket, symbol, logger);
         if(!PositionSelectByTicket(ticket)) continue;
         bool manual = PositionGetInteger(POSITION_MAGIC) != m_set.magic;
         if(manual && !PrepareManual(i, ticket, symbol, logger)) continue;
         string id = IntegerToString(PositionGetInteger(POSITION_IDENTIFIER));
         int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
         double entry = PositionGetDouble(POSITION_PRICE_OPEN);
         double current = PositionGetDouble(POSITION_SL);
         double brokerTp = PositionGetDouble(POSITION_TP);
         double target = brokerTp;
         bool runner = m_set.targetClosePct > 0.0;
         if(runner)
         {
            if(brokerTp > 0.0) SetTarget(id, brokerTp);
            target = GlobalVariableCheck(Flag("tgt_" + id)) ? GlobalVariableGet(Flag("tgt_" + id)) : 0.0;
         }
         double price = SymbolInfoDouble(symbol, d > 0 ? SYMBOL_BID : SYMBOL_ASK);

         if(!GlobalVariableCheck(Flag("last_" + id)) ||
            MathAbs(GlobalVariableGet(Flag("last_" + id)) - current) > tick / 2.0)
         {
            GlobalVariableSet(Flag("init_" + id), current);
            GlobalVariableSet(Flag("last_" + id), current);
         }

         if(GlobalVariableCheck(Flag("be_" + id)) && !GlobalVariableCheck(Flag("bep_" + id)))
            GlobalVariableSet(Flag("bep_" + id), entry);

         if(!GlobalVariableCheck(Flag("bep_" + id)) && BreakEvenReached(d, entry, target, price, m_set.breakEvenPct))
         {
            GlobalVariableSet(Flag("bep_" + id), CostCoveringPrice(symbol, d, entry, PositionGetInteger(POSITION_IDENTIFIER)));
            if(!PositionSelectByTicket(ticket)) continue;
         }

         double stops = SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL) * SymbolInfoDouble(symbol, SYMBOL_POINT);
         if(runner && target > 0.0 && d * (price - target) >= 0.0) GlobalVariableSet(Flag("hit_" + id), 1.0);
         double trail = GlobalVariableCheck(Flag("trail_" + id)) ? GlobalVariableGet(Flag("trail_" + id)) : 0.0;
         if(GlobalVariableCheck(Flag("hit_" + id)))
         {

            if(!GlobalVariableCheck(Flag("cut_" + id)))
            {
               double part = PartialVolume(PositionGetDouble(POSITION_VOLUME), m_set.targetClosePct,
                                           SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN),
                                           SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP));
               if(part <= 0.0 || Close(ticket, part, "target reached", logger)) GlobalVariableSet(Flag("cut_" + id), 1.0);
               else m_plan[i].stopRetryAt = TimeTradeServer() + 10;
               if(!PositionSelectByTicket(ticket)) continue;
            }
            double spread = SymbolInfoDouble(symbol, SYMBOL_ASK) - SymbolInfoDouble(symbol, SYMBOL_BID);
            double level = Normalize(symbol, TrailStop(entry, price, m_set.trailKeepPct / 100.0));

            if(d * (price - level) > stops && (trail <= 0.0 || d * (level - trail) >= spread))
            {
               trail = level;
               GlobalVariableSet(Flag("trail_" + id), trail);
            }
         }

         ulong newest = d > 0 ? newestBuy : newestSell;
         if(!manual && ticket != newest && PositionSelectByTicket(newest))
         {
            string lead = IntegerToString(PositionGetInteger(POSITION_IDENTIFIER));
            double follow = PositionGetDouble(POSITION_SL);
            if(GlobalVariableCheck(Flag("init_" + lead)))
               follow = DesiredStop(d, GlobalVariableGet(Flag("init_" + lead)),
                                    GlobalVariableCheck(Flag("bep_" + lead)) ? GlobalVariableGet(Flag("bep_" + lead)) : 0.0,
                                    GlobalVariableCheck(Flag("bep_" + lead)), 0.0,
                                    GlobalVariableCheck(Flag("trail_" + lead)) ? GlobalVariableGet(Flag("trail_" + lead)) : 0.0);
            if(follow > 0.0 && d * (price - follow) > stops && (trail <= 0.0 || d * (follow - trail) > 0.0))
            {
               trail = follow;
               GlobalVariableSet(Flag("trail_" + id), trail);
            }
         }
         if(!PositionSelectByTicket(ticket)) continue;

         double reverse = manual ? 0.0 : PendingPrice(symbol, -d, true);
         if(!manual && reverse <= 0.0) reverse = VirtualPrice(symbol, -d);
         bool even = GlobalVariableCheck(Flag("bep_" + id));
         double wanted = DesiredStop(d, GlobalVariableGet(Flag("init_" + id)),
                                     even ? GlobalVariableGet(Flag("bep_" + id)) : entry, even, reverse, trail);
         if(wanted > 0.0) wanted = Normalize(symbol, wanted);
         if(wanted > 0.0 && d * (price - wanted) <= stops) wanted = current;
         bool removeTp = runner && brokerTp > 0.0;
         if(MathAbs(wanted - current) <= tick / 2.0 && !removeTp) continue;

         MqlTradeRequest request;
         ZeroMemory(request);
         request.action = TRADE_ACTION_SLTP;
         request.position = ticket;
         request.symbol = symbol;
         request.sl = wanted;
         request.tp = runner ? 0.0 : brokerTp;

         bool essential = current <= 0.0 || removeTp || (d * (entry - current) > 0.0 && d * (wanted - entry) >= 0.0);
         if(!essential)
         {
            int made = Requests();
            if(made >= m_set.hardRequests) continue;
            if(GlobalVariableCheck(Flag("mod_" + id)) &&
               (long)TimeTradeServer() - (long)GlobalVariableGet(Flag("mod_" + id)) < TrailWaitSeconds(made)) continue;
         }
         GlobalVariableSet(Flag("mod_" + id), (double)TimeTradeServer());
         if(Send(request, "set stop loss to " + DoubleToString(wanted, (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS)), logger))
            GlobalVariableSet(Flag("last_" + id), wanted);
         else m_plan[i].stopRetryAt = TimeTradeServer() + 10;
      }
   }

   void CloseReplaced(const int i, const string symbol, CTradeLogger &logger)
   {
      if(TimeTradeServer() < m_plan[i].closeRetryAt) return;
      long newest = 0;
      int side = 0;
      for(int k = 0; k < PositionsTotal(); k++)
      {
         if(PositionGetTicket(k) == 0 || PositionGetInteger(POSITION_MAGIC) != m_set.magic ||
            PositionGetString(POSITION_SYMBOL) != symbol) continue;
         if(PositionGetInteger(POSITION_TIME_MSC) <= newest) continue;
         newest = PositionGetInteger(POSITION_TIME_MSC);
         side = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
      }
      if(side == 0) return;
      for(int k = 0; k < PositionsTotal(); k++)
      {
         if(PositionGetTicket(k) == 0 || PositionGetInteger(POSITION_MAGIC) != m_set.magic ||
            PositionGetString(POSITION_SYMBOL) != symbol) continue;
         if((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1) == side) continue;
         m_plan[i].closeRetryAt = TimeTradeServer() + 2;
         CloseOwn(symbol, -side, "reverse order triggered", logger);
         return;
      }
   }

   int Exposure(const string symbol, const int direction, const bool own)
   {
      int count = 0;
      for(int k = 0; k < PositionsTotal(); k++)
      {
         if(PositionGetTicket(k) == 0 || (PositionGetInteger(POSITION_MAGIC) == m_set.magic) != own) continue;
         if(symbol != "" && PositionGetString(POSITION_SYMBOL) != symbol) continue;
         int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
         if(direction == 0 || d == direction) count++;
      }
      for(int k = 0; k < OrdersTotal(); k++)
      {
         if(OrderGetTicket(k) == 0 || (OrderGetInteger(ORDER_MAGIC) == m_set.magic) != own) continue;
         if(symbol != "" && OrderGetString(ORDER_SYMBOL) != symbol) continue;
         if(direction == 0 || OrderDirection(OrderGetInteger(ORDER_TYPE)) == direction) count++;
      }
      return count;
   }

   bool AllReachedTarget(const string symbol, const int direction)
   {
      int open = 0;
      for(int k = 0; k < PositionsTotal(); k++)
      {
         if(PositionGetTicket(k) == 0 || PositionGetInteger(POSITION_MAGIC) != m_set.magic) continue;
         if(PositionGetString(POSITION_SYMBOL) != symbol) continue;
         if((PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1) != direction) continue;
         if(!GlobalVariableCheck(Flag("hit_" + IntegerToString(PositionGetInteger(POSITION_IDENTIFIER))))) return false;
         open++;
      }
      return open > 0;
   }

   double MarginFor(const string symbol, const int direction, const double volume, const double price)
   {
      double margin = 0.0;
      if(!OrderCalcMargin(direction > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, symbol, volume, price, margin))
         return -1.0;
      return margin;
   }

   double ProjectedMargin(const double extra)
   {
      double equity = AccountInfoDouble(ACCOUNT_EQUITY);
      if(equity <= 0.0) return -1.0;
      double total = AccountInfoDouble(ACCOUNT_MARGIN) + extra;
      for(int k = 0; k < OrdersTotal(); k++)
      {
         if(OrderGetTicket(k) == 0) continue;
         double m = MarginFor(OrderGetString(ORDER_SYMBOL), OrderDirection(OrderGetInteger(ORDER_TYPE)),
                              OrderGetDouble(ORDER_VOLUME_CURRENT), OrderGetDouble(ORDER_PRICE_OPEN));
         if(m < 0.0) return -1.0;
         total += m;
      }
      return 100.0 * total / equity;
   }

   bool InSession()
   {
      MqlDateTime t;
      TimeToStruct(TimeTradeServer(), t);
      if(m_set.sessionStart <= m_set.sessionEnd) return t.hour >= m_set.sessionStart && t.hour < m_set.sessionEnd;
      return t.hour >= m_set.sessionStart || t.hour < m_set.sessionEnd;
   }

   string Place(const SSignal &s, const SInstrumentState &st, CTradeLogger &logger)
   {
      string symbol = st.cfg.symbol;
      int d = s.direction;
      if(!InSession()) return "outside trading session";
      if(st.amaCheck == CHECK_MISMATCH) return "AMA mismatch";
      if(!m_set.autoLot && (st.cfg.lot <= 0.0 || st.lotStatus != "OK")) return "lot " + st.lotStatus;
      if(m_set.autoBuffer <= 0.0 && (st.cfg.entryBufferPoints < 0.0 || st.cfg.slBufferPoints < 0.0))
         return "buffers not set";
      if(SymbolInfoInteger(symbol, SYMBOL_TRADE_MODE) != SYMBOL_TRADE_MODE_FULL) return "broker restricts this symbol";
      string open_from = "";
      if(!MarketSettled(symbol, open_from)) return "market just opened: new orders from " + open_from + " server time";
      if(TimeTradeServer() - st.tickTime > 120) return "market closed or quotes stale";
      double bid = SymbolInfoDouble(symbol, SYMBOL_BID);
      double ask = SymbolInfoDouble(symbol, SYMBOL_ASK);
      double point = st.point;
      double spread = ask - bid;
      if(st.cfg.maxSpreadPoints >= 0.0 && spread / point > st.cfg.maxSpreadPoints) return "spread too high";

      if(Exposure(symbol, -d, false) > 0) return "manual or other-EA opposite trade on this symbol";
      if(!Hedging() && Exposure(symbol, 0, false) > 0) return "netting account: another trade uses this symbol";

      CancelLimits(symbol, d, logger);
      int have = Exposure(symbol, d, true);
      double lot = st.cfg.lot;
      int allowed = Hedging() ? m_set.maxPositions : 1;
      if(have >= allowed) return "position limit for this symbol";
      if(have > 0)
      {
         if(PendingPrice(symbol, d) > 0.0) return "an order for this symbol is already waiting";
         if(!AllReachedTarget(symbol, d)) return "next entry waits until earlier entries reach their target";
         if(!m_set.autoLot && st.cfg.secondLot > 0.0) lot = st.cfg.secondLot;
      }
      if(Exposure("", 0, true) - Exposure(symbol, -d, true) >= m_set.maxTotal) return "total position limit";
      double blank = m_set.autoBuffer * spread / point;
      double entryBuffer = st.cfg.entryBufferPoints < 0.0 ? blank : st.cfg.entryBufferPoints;
      double stopBuffer = st.cfg.slBufferPoints < 0.0 ? blank : st.cfg.slBufferPoints;

      double entry = s.level + d * entryBuffer * point + (d > 0 ? spread : 0.0);
      entry = Normalize(symbol, entry);
      double stops = SymbolInfoInteger(symbol, SYMBOL_TRADE_STOPS_LEVEL) * point;
      double market = d > 0 ? ask : bid;

      bool pullback = d * (market - entry) >= 0.0;
      if(MathAbs(market - entry) <= stops) return "WAIT";

      if(NoNewEntry() && !IsAdd(symbol, d))
      {
         if(!pullback && Exposure(symbol, -d, true) > 0) SetVirtual(symbol, d, entry, TimeTradeServer());
         return m_paused ? "NO NEW ENTRY is on" : "daily stop reached: no new order";
      }

      MqlRates m1[];
      if(CopyRates(symbol, g_signalTF, 1, 300, m1) < 20) return "no signal-chart history for stop loss";
      double swing = StopSwing(m1, d, entry, m_set.m1Left, m_set.m1Right);
      if(swing <= 0.0) return "no confirmed swing for stop loss";
      double stop = Normalize(symbol, swing - d * (spread + stopBuffer * point));
      if(MathAbs(entry - stop) <= stops + spread) return "stop loss too close for the broker";

      double perLot = 0.0;
      if(m_set.autoLot)
      {
         perLot = LossPerLot(symbol, d, entry, stop);
         double base = m_daily.Baseline;
         if(perLot <= 0.0 || base <= 0.0) return "risk cannot be calculated";
         double minLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
         lot = NormalizeDouble(RiskLot(base * m_set.riskPct / 100.0, base * m_set.maxRiskPct / 100.0, perLot, minLot,
                                       SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP),
                                       SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX), m_set.minLotOverCap), 8);
         if(lot <= 0.0)
            return "minimum lot risks " + DoubleToString(100.0 * minLot * perLot / base, 2) + "%, above the cap";
      }
      if(m_set.firstOrderWins && HasManual(symbol)) return "your manual order on this symbol came first";
      if(Requests() >= m_set.maxRequests) return "daily request limit reached";
      if(TradesToday() >= m_set.maxTrades) return "daily trade limit reached";
      CLotSizeManager lots;
      string lotReason = "";
      if(!lots.Validate(symbol, lot, lotReason)) return "lot " + lotReason;

      MqlRates m30[];
      double structure = 0.0;
      if(TargetBars(symbol, m_set.m30Bars, m30) >= 10)
      {
         double targets[];
         StructureTargets(m30, d, entry + d * stops, m_set.m30Left, m_set.m30Right, targets, m_set.patternOnly);
         structure = SelectTarget(targets, entry, stop, m_set.minRR);
      }

      double target = Normalize(symbol, FinalTarget(entry, stop, structure, m_set.minRR, m_set.fallbackRR));

      if(pullback && d * (market - target) >= 0.0) return "target already reached";

      double wanted = lot, margin = 0.0, used = 0.0;
      string marginWhy = FitMargin(symbol, d, entry, lot, margin, used);
      if(marginWhy != "") return marginWhy;
      if(lot < wanted - 0.000001)
         logger.Event("WARN", symbol, "margin limit: lot reduced from " + DoubleToString(wanted, 2) + " to " +
                      DoubleToString(lot, 2));

      MqlTradeRequest request;
      ZeroMemory(request);
      request.action = TRADE_ACTION_PENDING;
      request.symbol = symbol;
      request.magic = m_set.magic;
      request.volume = lot;
      if(pullback) request.type = d > 0 ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_SELL_LIMIT;
      else request.type = d > 0 ? ORDER_TYPE_BUY_STOP : ORDER_TYPE_SELL_STOP;
      request.price = entry;
      request.sl = stop;
      request.tp = target;
      request.type_filling = ORDER_FILLING_RETURN;
      request.type_time = ORDER_TIME_GTC;
      request.comment = (m_set.autoLot ? "KCBR " : "KCB ") + s.setup + " " + IntegerToString((long)s.barTime);

      MqlTradeCheckResult check;
      ZeroMemory(check);
      if(!OrderCheck(request, check))
      {
         if(PriceMoved(check.retcode)) return "WAIT";
         return "order check failed: " + IntegerToString(check.retcode) + " " + check.comment;
      }

      double risk = 0.0;
      if(!OrderCalcProfit(d > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, symbol, lot, entry, stop, risk)) risk = 0.0;
      string kind = d > 0 ? "BUY " : "SELL ";
      if(pullback) kind += "LIMIT ";
      else kind += "STOP ";
      string plan = kind + DoubleToString(entry, st.digits) +
                    " SL " + DoubleToString(stop, st.digits) +
                    " TP " + DoubleToString(target, st.digits) +
                    " RR " + DoubleToString(RewardRisk(entry, stop, target), 2) +
                    " lot " + DoubleToString(lot, 2) +
                    " risk " + DoubleToString(m_set.autoLot ? lot * perLot : MathAbs(risk), 2) +
                    (m_set.autoLot ? " (" + DoubleToString(100.0 * lot * perLot / m_daily.Baseline, 2) + "%)" : "");

      if(!Send(request, plan, logger)) return PriceMoved(m_retcode) ? "WAIT" : "broker refused the order";
      ClearVirtual(symbol, d);
      return "";
   }

   void Invalidate(const int i, const SInstrumentState &st, CTradeLogger &logger)
   {
      string symbol = st.cfg.symbol;
      MqlRates bars[];
      double amas[];
      bool two = CopyRates(symbol, g_signalTF, 1, 2, bars) == 2 && CopyBuffer(st.amaHandle, 0, 1, 2, amas) == 2;
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_MAGIC) != m_set.magic || OrderGetString(ORDER_SYMBOL) != symbol) continue;
         int d = OrderDirection(OrderGetInteger(ORDER_TYPE));
         long age = (long)(TimeTradeServer() - (datetime)OrderGetInteger(ORDER_TIME_SETUP));
         string why = "";

         if(two && bars[1].time + PeriodSeconds(g_signalTF) > (datetime)OrderGetInteger(ORDER_TIME_SETUP) &&
            TwoClosedAcross(d, bars[0].close, amas[0], bars[1].close, amas[1]))
            why = "two candles closed back across the AMA";
         else if(m_set.expiryBars > 0 && age >= m_set.expiryBars * PeriodSeconds(g_signalTF))
            why = "expired";
         else if(Exposure(symbol, -d, false) > 0)
            why = "opposite manual or other-EA trade";
         if(why != "") Cancel(ticket, symbol, why, logger);
      }

      for(int side = -1; side <= 1; side += 2)
      {
         if(VirtualPrice(symbol, side) <= 0.0) continue;
         datetime when = (datetime)GlobalVariableGet(VirtualTime(symbol, side));
         bool across = two && bars[1].time + PeriodSeconds(g_signalTF) > when &&
                       TwoClosedAcross(side, bars[0].close, amas[0], bars[1].close, amas[1]);
         if(across || (m_set.expiryBars > 0 && TimeTradeServer() - when >= m_set.expiryBars * PeriodSeconds(g_signalTF)))
            ClearVirtual(symbol, side);
      }
   }

   void CheckLimits(CTradeLogger &logger)
   {
      m_daily.Roll();
      bool stopped = DayStopped();
      if(stopped != m_dayStopLogged)
      {
         m_dayStopLogged = stopped;
         logger.Event("WARN", "", stopped ? "Daily stop reached: no new trades; open trades managed and added to as usual"
                                          : "Day loss is below the daily stop again: new trades allowed");
      }
      if(m_daily.Locked) return;
      double equity = AccountInfoDouble(ACCOUNT_EQUITY);
      if(equity <= 0.0) return;
      double pct = m_set.dailyLossPct;
      if(m_set.extraDailyPct > 0.0) pct = MathMin(pct, m_set.extraDailyPct);
      string why = "";
      if(LossLimitHit(m_daily.Baseline, equity, Capital(), pct)) why = "daily loss limit";
      else if(LossLimitHit(Capital(), equity, Capital(), m_set.overallPct)) why = "overall loss limit";
      else if(m_set.floatingPct > 0.0 && Capital() > 0.0 &&
              -AccountInfoDouble(ACCOUNT_PROFIT) >= 0.8 * Capital() * m_set.floatingPct / 100.0)
         why = "floating loss near the limit";
      if(why == "") return;
      m_daily.Lock();
      logger.Event("CRITICAL", "", "DAILY LOCK: " + why);
      if(Blocker() == "") Alert("KakaCrackerBushmaster DAILY LOCK: " + why);
   }

public:
   CTradeManager() { m_armed = 0; m_guardSince = 0; m_newsRetry = 0; m_failedAt = 0; }

   double Capital()
   {
      if(m_set.capital > 0.0) return m_set.capital;
      return GlobalVariableCheck(CapitalName()) ? GlobalVariableGet(CapitalName()) : 0.0;
   }

   bool Armed() { return m_armed != 0 && m_armed == AccountInfoInteger(ACCOUNT_LOGIN); }

   void StopTrading(CTradeLogger &logger)
   {
      m_armed = 0;
      for(int i = 0; i < ArraySize(m_plan); i++) m_plan[i].waiting = false;
      CancelOwn("", 0, "trading switched off", logger);
      logger.Event("WARN", "", "Trading switched OFF. Open positions keep their SL and TP.");
   }

   string StartInfo()
   {
      string why = Precheck();
      if(why != "") return "Cannot start: " + why;
      double capital = Capital() > 0.0 ? Capital() : AccountInfoDouble(ACCOUNT_BALANCE);
      string kind = Live() ? "LIVE REAL MONEY" : "DEMO";
      return kind + " | capital " + DoubleToString(capital, 0) + " | daily limit " +
             DoubleToString(capital * m_set.dailyLossPct / 100.0, 0);
   }

   bool StartTrading(CTradeLogger &logger)
   {
      if(Precheck() != "") return false;
      double capital = Capital() > 0.0 ? Capital() : AccountInfoDouble(ACCOUNT_BALANCE);
      if(capital <= 0.0) return false;
      if(m_set.capital <= 0.0) GlobalVariableSet(CapitalName(), capital);
      m_armed = AccountInfoInteger(ACCOUNT_LOGIN);
      logger.Event("WARN", "", "Trading switched ON by user");
      return true;
   }

   void NewsFlatten(CTradeLogger &logger)
   {
      if(!Armed() || TimeLocal() < m_newsRetry) return;
      for(int k = OrdersTotal() - 1; k >= 0; k--)
      {
         ulong ticket = OrderGetTicket(k);
         if(ticket == 0 || OrderGetInteger(ORDER_TYPE) < ORDER_TYPE_BUY_LIMIT) continue;
         string symbol = OrderGetString(ORDER_SYMBOL);
         if(g_news.BlockedUntil(symbol) == 0) continue;
         m_newsRetry = TimeLocal() + 2;
         Cancel(ticket, symbol, "news time", logger);
      }
      for(int k = PositionsTotal() - 1; k >= 0; k--)
      {
         ulong ticket = PositionGetTicket(k);
         if(ticket == 0 || g_news.BlockedUntil(PositionGetString(POSITION_SYMBOL)) == 0) continue;
         m_newsRetry = TimeLocal() + 2;
         Close(ticket, PositionGetDouble(POSITION_VOLUME), "news time", logger);
      }
   }

   void Init(const STradeSettings &settings, const int rows)
   {
      m_set = settings;
      m_daily.Init();
      ArrayResize(m_plan, rows);
      for(int i = 0; i < rows; i++)
      {
         ZeroMemory(m_plan[i]);
         m_plan[i].waiting = false;
         m_plan[i].note = "";
      }
      bool tester = (bool)MQLInfoInteger(MQL_TESTER);
      m_paused = !tester && GlobalVariableCheck(PauseName());
      GlobalVariableDel(Flag("stopped"));
      m_dayStopLogged = false;
   }

   void TogglePause(CTradeLogger &logger)
   {
      m_paused = !m_paused;
      if(m_paused) GlobalVariableSet(PauseName(), 1.0);
      else GlobalVariableDel(PauseName());
      logger.Event("WARN", "", m_paused ? "NO NEW ENTRY on: open trades managed and added to" : "New entries allowed");
   }

   bool Paused()  { return m_paused; }
   bool NoNewEntry() { return m_paused || DayStopped(); }
   string StopName() { return Flag("daystop_" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN))); }

   double DayStop()
   {
      double typed = GlobalVariableCheck(StopName()) ? GlobalVariableGet(StopName()) : 0.0;
      double pct = m_set.dailyLossPct;
      if(m_set.extraDailyPct > 0.0) pct = MathMin(pct, m_set.extraDailyPct);
      return DayStopAmount(typed, Capital(), pct);
   }

   void SetDayStop(const double amount, CTradeLogger &logger)
   {
      if(amount > 0.0) GlobalVariableSet(StopName(), amount);
      else GlobalVariableDel(StopName());
      logger.Event("WARN", "", "Daily stop set to " + DoubleToString(DayStop(), 2));
   }

   bool DayStopped()
   {
      double stop = DayStop();
      return stop > 0.0 && m_daily.Baseline > 0.0 &&
             m_daily.Baseline - AccountInfoDouble(ACCOUNT_EQUITY) >= stop - 0.000001;
   }

   void OnSignal(const int i, const SInstrumentState &st, const SSignal &s, CTradeLogger &logger)
   {
      if(!Armed() && !MQLInfoInteger(MQL_TESTER)) return;
      string blocked = Blocker();
      if(blocked != "") { Note(i, st.cfg.symbol, "not traded: " + blocked, logger, "WARN"); return; }

      CancelOwn(st.cfg.symbol, -s.direction, "opposite signal", logger);
      ClearVirtual(st.cfg.symbol, -s.direction);
      if(!Hedging()) CloseOwn(st.cfg.symbol, -s.direction, "opposite signal", logger);
      m_plan[i].signal = s;
      m_plan[i].created = TimeTradeServer();
      m_plan[i].waiting = true;
   }

   void Manage(const int i, const SInstrumentState &st, CTradeLogger &logger)
   {
      if(!st.cfg.enabled || !st.symbolValid) return;
      CloseReplaced(i, st.cfg.symbol, logger);
      if(!Armed()) m_guardSince = 0;
      else
      {
         if(m_guardSince == 0) m_guardSince = (long)TimeTradeServer() * 1000;
         RejectLate(i, st.cfg.symbol, logger);
      }
      if(Armed() && g_news.BlockedUntil(st.cfg.symbol) > 0)
      {
         m_plan[i].waiting = false;
         return;
      }
      ManageStops(i, st.cfg.symbol, logger);
      string blocked = Blocker();
      if(blocked != "")
      {
         m_plan[i].waiting = false;
         if(TimeTradeServer() >= m_plan[i].retryAt && Exposure(st.cfg.symbol, 0, true) > 0)
         {

            m_plan[i].retryAt = TimeTradeServer() + 5;
            CancelOwn(st.cfg.symbol, 0, "trading switched off", logger);
            if(m_daily.Locked) CloseOwn(st.cfg.symbol, 0, "daily lock", logger);
         }
         return;
      }
      string symbol = st.cfg.symbol;
      bool retry = TimeTradeServer() >= m_plan[i].retryAt;

      if(m_daily.Locked)
      {
         m_plan[i].waiting = false;
         if(!retry) return;
         m_plan[i].retryAt = TimeTradeServer() + 5;
         CancelOwn(symbol, 0, "daily lock", logger);
         CloseOwn(symbol, 0, "daily lock", logger);
         return;
      }
      if(NoNewEntry() && retry && PendingPrice(symbol, 1) + PendingPrice(symbol, -1) > 0.0)
      {
         m_plan[i].retryAt = TimeTradeServer() + 5;
         CancelNewOrders(symbol, logger);
      }

      if(st.hasM1 && st.m1.time != m_plan[i].lastBar)
      {
         m_plan[i].lastBar = st.m1.time;
         Invalidate(i, st, logger);
      }
      if(retry && ProjectedMargin(0.0) > m_set.marginHardPct && Exposure(symbol, 0, true) > 0)
      {
         m_plan[i].retryAt = TimeTradeServer() + 5;
         CancelOwn(symbol, 0, "margin ceiling", logger);
      }

      if(!m_plan[i].waiting) return;
      int d = m_plan[i].signal.direction;
      if(TimeTradeServer() - m_plan[i].created > 60 || d * (st.m1.close - st.ama) < 0.0)
      {
         m_plan[i].waiting = false;
         Note(i, symbol, "signal dropped before it could be placed", logger, "WARN");
         return;
      }
      if(PendingPrice(symbol, -d) > 0.0 || (!Hedging() && Exposure(symbol, -d, true) > 0))
      {
         if(!retry) return;
         m_plan[i].retryAt = TimeTradeServer() + 5;
         CancelOwn(symbol, -d, "opposite signal", logger);
         if(!Hedging()) CloseOwn(symbol, -d, "opposite signal", logger);
         return;
      }
      if(TimeTradeServer() < m_plan[i].placeRetryAt) return;
      string reason = Place(m_plan[i].signal, st, logger);
      if(reason == "WAIT")
      {
         m_plan[i].placeRetryAt = TimeTradeServer() + 2;
         return;
      }
      m_plan[i].waiting = false;
      if(reason == "") m_plan[i].note = "order placed " + TimeToString(TimeTradeServer(), TIME_MINUTES);
      else
      {
         m_plan[i].note = "";
         Note(i, symbol, "not traded: " + reason, logger, "WARN");
      }
   }

   void Update(CTradeLogger &logger) { CheckLimits(logger); }

   string Header()
   {
      string blocked = Blocker();
      if(blocked != "") return blocked;
      if(m_daily.Locked) return "DAILY LOCK until next broker day";
      if(DayStopped()) return "DAILY STOP - no new trades";
      string account = "DEMO";
      if(Live()) account = "LIVE";
      if(m_paused) return account + " - NO NEW ENTRY";
      return account + " AUTO TRADING ON";
   }

   double DayBase() { return m_daily.Baseline > 0.0 ? m_daily.Baseline : AccountInfoDouble(ACCOUNT_EQUITY); }

   int Requests() { return GlobalVariableCheck(RequestName()) ? (int)GlobalVariableGet(RequestName()) : 0; }

   int TradesToday()
   {
      int n = OrdersTotal();
      if(HistorySelect(TimeTradeServer() - TimeTradeServer() % 86400, TimeTradeServer() + 60))
         for(int k = 0; k < HistoryDealsTotal(); k++)
            if(HistoryDealGetInteger(HistoryDealGetTicket(k), DEAL_ENTRY) == DEAL_ENTRY_IN) n++;
      return n;
   }

   string LimitLine()
   {
      return "Today: trades " + IntegerToString(TradesToday()) + "/" + IntegerToString(m_set.maxTrades) +
             "  requests " + IntegerToString(Requests()) + "/" + IntegerToString(m_set.maxRequests);
   }

   string DayLine()
   {
      return "Day start " + DoubleToString(m_daily.Baseline, 2) + "  day P/L " +
             DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY) - m_daily.Baseline, 2);
   }

   string TodayLine()
   {
      double running = AccountInfoDouble(ACCOUNT_PROFIT);
      double total = AccountInfoDouble(ACCOUNT_EQUITY) - m_daily.Baseline;
      return "TODAY " + DoubleToString(total, 2) + "   running " + DoubleToString(running, 2) +
             "   closed " + DoubleToString(m_daily.ClosedToday(), 2);
   }

   void DrawTargets()
   {
      for(long chart = ChartFirst(); chart >= 0; chart = ChartNext(chart))
      {
         string symbol = ChartSymbol(chart);
         string keep = "|";
         bool changed = false;
         for(int k = 0; k < PositionsTotal(); k++)
         {
            if(PositionGetTicket(k) == 0 || !Managed() || PositionGetString(POSITION_SYMBOL) != symbol) continue;
            string id = IntegerToString(PositionGetInteger(POSITION_IDENTIFIER));
            double target = PositionGetDouble(POSITION_TP);
            if(target <= 0.0 && GlobalVariableCheck(Flag("tgt_" + id))) target = GlobalVariableGet(Flag("tgt_" + id));
            if(target <= 0.0) continue;
            string name = MAT_TARGET_PREFIX + id;
            keep += name + "|";
            int d = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY ? 1 : -1;
            double entry = PositionGetDouble(POSITION_PRICE_OPEN);
            double tick = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
            int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
            bool movable = m_set.targetClosePct > 0.0 && (Armed() || MQLInfoInteger(MQL_TESTER));

            if(movable && ObjectFind(chart, name) >= 0)
            {
               double line = ObjectGetDouble(chart, name, OBJPROP_PRICE);
               if(MathAbs(line - StringToDouble(ObjectGetString(chart, name, OBJPROP_TOOLTIP))) > tick / 2.0)
               {
                  double moved = Normalize(symbol, line);
                  double price = SymbolInfoDouble(symbol, d > 0 ? SYMBOL_BID : SYMBOL_ASK);

                  if(d * (moved - entry) > 0.0 && d * (moved - price) > 0.0)
                  {
                     SetTarget(id, moved);
                     target = moved;
                  }
               }
            }
            string text = (d > 0 ? "BUY" : "SELL") + (GlobalVariableCheck(Flag("hit_" + id)) ? " TARGET REACHED " : " TARGET ") +
                          DoubleToString(target, digits);
            double initial = GlobalVariableCheck(Flag("init_" + id)) ? GlobalVariableGet(Flag("init_" + id)) : 0.0;
            if(initial > 0.0 && d * (entry - initial) > 0.0)
               text += "  RR " + DoubleToString(RewardRisk(entry, initial, target), 2);
            if(!GlobalVariableCheck(Flag("bep_" + id)))
               text += "  BE at " + DoubleToString(entry + (target - entry) * m_set.breakEvenPct / 100.0, digits);
            if(ObjectFind(chart, name) < 0)
            {
               if(!ObjectCreate(chart, name, OBJ_HLINE, 0, 0, target)) continue;
               ObjectSetInteger(chart, name, OBJPROP_COLOR, clrYellow);
               ObjectSetInteger(chart, name, OBJPROP_WIDTH, 2);
               ChartSetInteger(chart, CHART_SHOW_OBJECT_DESCR, true);
               changed = true;
            }
            ObjectSetInteger(chart, name, OBJPROP_SELECTABLE, movable);
            if(ObjectGetString(chart, name, OBJPROP_TEXT) != text ||
               MathAbs(ObjectGetDouble(chart, name, OBJPROP_PRICE) - target) > tick / 2.0)
            {
               ObjectSetDouble(chart, name, OBJPROP_PRICE, target);
               ObjectSetString(chart, name, OBJPROP_TOOLTIP, DoubleToString(target, digits));
               ObjectSetString(chart, name, OBJPROP_TEXT, text);
               changed = true;
            }
         }
         for(int n = ObjectsTotal(chart, 0, OBJ_HLINE) - 1; n >= 0; n--)
         {
            string name = ObjectName(chart, n, 0, OBJ_HLINE);
            if(StringFind(name, MAT_TARGET_PREFIX) != 0 || StringFind(keep, "|" + name + "|") >= 0) continue;
            ObjectDelete(chart, name);
            changed = true;
         }
         if(changed) ChartRedraw(chart);
      }
   }

   void RemoveTargetLines()
   {
      for(long chart = ChartFirst(); chart >= 0; chart = ChartNext(chart))
      {
         ObjectsDeleteAll(chart, MAT_TARGET_PREFIX);
         ChartRedraw(chart);
      }
   }

   void Diagnose(const SInstrumentState &st, const int d, string &cells[])
   {
      ArrayResize(cells, 9);
      for(int c = 0; c < 9; c++) cells[c] = "-";
      string symbol = st.cfg.symbol;
      double minLot = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
      cells[3] = DoubleToString(ProjectedMargin(0.0), 2);
      cells[5] = DoubleToString(minLot, 2) + " / " + DoubleToString(SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP), 2);
      cells[6] = DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE), 8);
      cells[7] = DoubleToString(SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE_LOSS), 8);
      double bid = SymbolInfoDouble(symbol, SYMBOL_BID), ask = SymbolInfoDouble(symbol, SYMBOL_ASK);
      double entry = d > 0 ? ask : bid;
      MqlRates m1[];
      if(entry <= 0.0 || CopyRates(symbol, g_signalTF, 1, 300, m1) < 20) { cells[8] = "no data"; return; }
      double swing = StopSwing(m1, d, entry, m_set.m1Left, m_set.m1Right);
      if(swing <= 0.0) { cells[8] = "no swing stop"; return; }
      double buffer = st.cfg.slBufferPoints < 0.0 ? m_set.autoBuffer * (ask - bid) : st.cfg.slBufferPoints * st.point;
      double stop = Normalize(symbol, swing - d * (ask - bid + buffer));
      double per = LossPerLot(symbol, d, entry, stop);
      double base = m_daily.Baseline;
      if(per <= 0.0 || base <= 0.0) { cells[8] = "risk unknown"; return; }
      double lot = st.cfg.lot;
      if(m_set.autoLot)
         lot = NormalizeDouble(RiskLot(base * m_set.riskPct / 100.0, base * m_set.maxRiskPct / 100.0, per, minLot,
                                       SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP),
                                       SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX), m_set.minLotOverCap), 8);
      if(lot <= 0.0)
      {
         cells[1] = DoubleToString(minLot * per, 2);
         cells[8] = "SKIP: min lot over risk";
         return;
      }
      double margin = 0.0, used = 0.0, wanted = lot;
      string why = FitMargin(symbol, d, entry, lot, margin, used);
      cells[0] = why == "" ? DoubleToString(lot, 2) : "0";
      cells[1] = DoubleToString(lot * per, 2);
      cells[2] = DoubleToString(margin, 2);
      cells[4] = DoubleToString(used, 2);
      cells[8] = why != "" ? "SKIP: margin" : (lot < wanted - 0.000001 ? "cut by margin" : "OK");
   }

   string NoteText(const int i) { return i >= 0 && i < ArraySize(m_plan) ? m_plan[i].note : ""; }

   void LogDeal(const ulong deal, CTradeLogger &logger)
   {
      if(!HistoryDealSelect(deal) || HistoryDealGetInteger(deal, DEAL_MAGIC) != m_set.magic) return;
      long entry = HistoryDealGetInteger(deal, DEAL_ENTRY);
      string action = "closed ";
      if(entry == DEAL_ENTRY_IN) action = "opened ";
      string side = "sell ";
      if(HistoryDealGetInteger(deal, DEAL_TYPE) == DEAL_TYPE_BUY) side = "buy ";
      logger.Event("DEAL", HistoryDealGetString(deal, DEAL_SYMBOL), action + side +
                   DoubleToString(HistoryDealGetDouble(deal, DEAL_VOLUME), 2) + " at " +
                   DoubleToString(HistoryDealGetDouble(deal, DEAL_PRICE), 5) + " profit " +
                   DoubleToString(HistoryDealGetDouble(deal, DEAL_PROFIT), 2) + " commission " +
                   DoubleToString(HistoryDealGetDouble(deal, DEAL_COMMISSION), 2) + " swap " +
                   DoubleToString(HistoryDealGetDouble(deal, DEAL_SWAP), 2) + " " +
                   EnumToString((ENUM_DEAL_REASON)HistoryDealGetInteger(deal, DEAL_REASON)));
   }
};

#define MAT_PREFIX  "MATP_"
#define MAT_COLUMNS 13

class CDashboardPanel
{
private:
   long m_chart;
   long m_foreground;
   bool m_small;
   bool m_diag;
   uint m_diagTime;
   bool m_form;
   int m_page;
   string m_picked;
   string m_message;
   string m_stopShown;

   int ColumnX(const int c)
   {
      int x[MAT_COLUMNS] = {12, 92, 172, 252, 310, 420, 500, 585, 670, 735, 830, 1000, 1110};
      return x[c];
   }

   void Cell(const string name, const int x, const int y, const string text, const color clr)
   {
      string id = MAT_PREFIX + name;
      if(ObjectFind(m_chart, id) < 0)
      {
         ObjectCreate(m_chart, id, OBJ_LABEL, 0, 0, 0);
         ObjectSetInteger(m_chart, id, OBJPROP_CORNER, CORNER_LEFT_UPPER);
         ObjectSetInteger(m_chart, id, OBJPROP_FONTSIZE, 8);
         ObjectSetString(m_chart, id, OBJPROP_FONT, "Consolas");
         ObjectSetInteger(m_chart, id, OBJPROP_SELECTABLE, false);
      }
      ObjectSetInteger(m_chart, id, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(m_chart, id, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(m_chart, id, OBJPROP_COLOR, clr);
      ObjectSetString(m_chart, id, OBJPROP_TEXT, text == "" ? " " : text);
   }

   void Button(const string name, const int x, const int y, const string text, const color back)
   {
      string id = MAT_PREFIX + name;
      if(ObjectFind(m_chart, id) < 0)
      {
         ObjectCreate(m_chart, id, OBJ_BUTTON, 0, 0, 0);
         ObjectSetInteger(m_chart, id, OBJPROP_XSIZE, 110);
         ObjectSetInteger(m_chart, id, OBJPROP_YSIZE, 18);
         ObjectSetInteger(m_chart, id, OBJPROP_FONTSIZE, 8);
         ObjectSetInteger(m_chart, id, OBJPROP_COLOR, clrWhite);
         ObjectSetInteger(m_chart, id, OBJPROP_SELECTABLE, false);
      }
      ObjectSetInteger(m_chart, id, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(m_chart, id, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(m_chart, id, OBJPROP_BGCOLOR, back);
      ObjectSetInteger(m_chart, id, OBJPROP_STATE, false);
      ObjectSetString(m_chart, id, OBJPROP_TEXT, text);
   }

   void Background(const int height)
   {
      string id = MAT_PREFIX;
      id += "bg";
      if(ObjectFind(m_chart, id) < 0)
      {
         ObjectCreate(m_chart, id, OBJ_RECTANGLE_LABEL, 0, 0, 0);
         ObjectSetInteger(m_chart, id, OBJPROP_XDISTANCE, 4);
         ObjectSetInteger(m_chart, id, OBJPROP_YDISTANCE, 18);
         ObjectSetInteger(m_chart, id, OBJPROP_XSIZE, 1210);
         ObjectSetInteger(m_chart, id, OBJPROP_BGCOLOR, clrBlack);
         ObjectSetInteger(m_chart, id, OBJPROP_BORDER_TYPE, BORDER_FLAT);
         ObjectSetInteger(m_chart, id, OBJPROP_SELECTABLE, false);
      }
      ObjectSetInteger(m_chart, id, OBJPROP_YSIZE, height);
   }

public:
   void Init(const long chart)
   {
      m_chart = chart;
      ObjectsDeleteAll(m_chart, MAT_PREFIX);
      m_foreground = ChartGetInteger(m_chart, CHART_FOREGROUND);
      ChartSetInteger(m_chart, CHART_FOREGROUND, false);
   }

   void StopBox(const int x, const int y, const string value)
   {
      string id = string(MAT_PREFIX) + "daystop";
      if(ObjectFind(m_chart, id) < 0)
      {
         ObjectCreate(m_chart, id, OBJ_EDIT, 0, 0, 0);
         ObjectSetInteger(m_chart, id, OBJPROP_XSIZE, 80);
         ObjectSetInteger(m_chart, id, OBJPROP_YSIZE, 18);
         ObjectSetInteger(m_chart, id, OBJPROP_FONTSIZE, 8);
         ObjectSetInteger(m_chart, id, OBJPROP_BGCOLOR, clrWhite);
         ObjectSetInteger(m_chart, id, OBJPROP_COLOR, clrBlack);
         m_stopShown = "";
      }
      ObjectSetInteger(m_chart, id, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(m_chart, id, OBJPROP_YDISTANCE, y);
      if(value != m_stopShown) ObjectSetString(m_chart, id, OBJPROP_TEXT, value);
      m_stopShown = value;
   }

   void RefreshStopBox() { m_stopShown = ""; }

   void ToggleSize()
   {
      m_small = !m_small;
      ObjectsDeleteAll(m_chart, MAT_PREFIX);
   }

   CDashboardPanel() { m_small = false; m_diag = false; m_diagTime = 0; m_form = false; m_page = 0; m_picked = "ALL"; }

   void Edit(const string name, const int x, const int y, const string initial)
   {
      string id = MAT_PREFIX + name;
      if(ObjectFind(m_chart, id) >= 0) return;
      ObjectCreate(m_chart, id, OBJ_EDIT, 0, 0, 0);
      ObjectSetInteger(m_chart, id, OBJPROP_XDISTANCE, x);
      ObjectSetInteger(m_chart, id, OBJPROP_YDISTANCE, y);
      ObjectSetInteger(m_chart, id, OBJPROP_XSIZE, 90);
      ObjectSetInteger(m_chart, id, OBJPROP_YSIZE, 18);
      ObjectSetInteger(m_chart, id, OBJPROP_BGCOLOR, clrWhite);
      ObjectSetInteger(m_chart, id, OBJPROP_COLOR, clrBlack);
      ObjectSetString(m_chart, id, OBJPROP_TEXT, initial);
   }

   string Typed(const string name) { return ObjectGetString(m_chart, MAT_PREFIX + name, OBJPROP_TEXT); }

   bool ClockOk(const string t)
   {
      string p[];
      if(StringSplit(t, ':', p) != 2 || StringLen(p[1]) != 2 || StringLen(p[0]) < 1) return false;
      long h = StringToInteger(p[0]), m = StringToInteger(p[1]);
      return h >= 0 && h < 24 && m >= 0 && m < 60 && StringGetCharacter(p[0], 0) >= '0' && StringGetCharacter(p[0], 0) <= '9';
   }

   void Form(const bool open)
   {
      m_form = open;
      m_message = "";
      m_page = 0;
      m_stopShown = "";
      ObjectsDeleteAll(m_chart, MAT_PREFIX);
   }

   void AddWindow()
   {
      string date = Typed("date"), from = Typed("from"), to = Typed("to");
      datetime day = StringToTime(date);
      if(StringLen(date) != 10 || day <= 0 || !ClockOk(from) || !ClockOk(to) || from == to)
      { m_message = "Use date 2026.12.31 and times like 16:00"; return; }
      datetime a = StringToTime(date + " " + from), b = StringToTime(date + " " + to);
      if(b < a) b += 86400;
      if(b <= TimeLocal()) { m_message = "That time has already passed"; return; }
      g_news.Push(a, b, m_picked);
      g_news.Save();
      m_message = "Added";
   }

   bool Click(const string name, CMarketScanner &scanner, CTradeManager &trader, CTradeLogger &logger)
   {
      if(name == "news") { Form(true); return true; }
      if(name == "trade" && !trader.Armed()) { Form(true); return true; }
      if(!m_form) return false;
      if(name == "back") Form(false);
      else if(name == "go") { if(trader.StartTrading(logger)) Form(false); }
      else if(name == "add") AddWindow();
      else if(name == "page") m_page++;
      else if(name == "all") m_picked = "ALL";
      else if(StringFind(name, "sym") == 0)
      {
         SInstrumentState s;
         if(scanner.Get((int)StringToInteger(StringSubstr(name, 3)), s))
         {
            string key = "|" + s.cfg.symbol + "|";
            if(m_picked == "ALL") m_picked = key;
            else if(StringFind(m_picked, key) >= 0) StringReplace(m_picked, key, "|");
            else m_picked += s.cfg.symbol + "|";
            if(m_picked == "|") m_picked = "ALL";
         }
      }
      else if(StringFind(name, "del") == 0)
      {
         g_news.Remove((int)StringToInteger(StringSubstr(name, 3)));
         ObjectsDeleteAll(m_chart, MAT_PREFIX);
      }
      return true;
   }

   void RenderForm(CMarketScanner &scanner, CTradeManager &trader)
   {
      Background(400);
      Cell("title", 12, 24, "PUT NEWS TIME (your local time) - all trades close, then resume", clrGold);
      Cell("now", 620, 24, "Now " + TimeToString(TimeLocal(), TIME_DATE|TIME_MINUTES), clrWhite);
      Cell("l1", 12, 48, "Date", clrSilver);   Edit("date", 50, 45, TimeToString(TimeLocal(), TIME_DATE));
      Cell("l2", 160, 48, "From", clrSilver);  Edit("from", 200, 45, "16:00");
      Cell("l3", 310, 48, "To", clrSilver);    Edit("to", 340, 45, "16:05");
      Button("add", 450, 45, "ADD TIME", clrGreen);
      Button("all", 12, 70, "ALL", m_picked == "ALL" ? clrGreen : clrDimGray);
      for(int r = 0; r < scanner.Count(); r++)
      {
         SInstrumentState s;
         if(!scanner.Get(r, s)) continue;
         Button("sym" + IntegerToString(r), 130 + r * 118, 70, s.cfg.symbol,
                StringFind(m_picked, "|" + s.cfg.symbol + "|") >= 0 ? clrGreen : clrDimGray);
      }
      Cell("msg", 570, 48, m_message, clrOrange);
      int total = ArraySize(g_news.w);
      if(m_page * 10 >= total) m_page = 0;
      for(int r = 0; r < 10; r++)
      {
         int i = m_page * 10 + r, y = 96 + r * 20;
         string n = IntegerToString(r);
         if(i >= total)
         {
            Cell("w" + n, 12, y, "", clrWhite);
            Cell("s" + n, 300, y, "", clrWhite);
            continue;
         }
         string names = g_news.w[i].symbols;
         StringReplace(names, "|", " ");
         Cell("w" + n, 12, y, TimeToString(g_news.w[i].from, TIME_DATE|TIME_MINUTES) + " - " +
              TimeToString(g_news.w[i].to, TIME_MINUTES), clrWhite);
         Cell("s" + n, 300, y, StringSubstr(names, 0, 63), clrWhite);
         Button("del" + IntegerToString(i), 700, y - 3, "REMOVE", clrFireBrick);
      }
      Cell("count", 12, 300, IntegerToString(total) + " saved, cleared after Friday close. Page " +
           IntegerToString(m_page + 1), clrSilver);
      if(total > 10) Button("page", 450, 297, "NEXT PAGE", clrDarkSlateGray);
      if(!trader.Armed())
      {
         Cell("warn", 12, 326, StringSubstr(trader.StartInfo(), 0, 63), clrOrange);
         Cell("warn2", 12, 342, "Confirm = EA may send orders, and its AMA matches your chart.", clrOrange);
         Button("go", 12, 364, "CONFIRM & START", clrGreen);
         Button("back", 130, 364, "BACK", clrDarkSlateGray);
      }
      else
      {
         Cell("warn", 12, 326, "Trading is ON. New times apply at once.", clrLime);
         Cell("warn2", 12, 342, "", clrLime);
         Button("back", 12, 364, "BACK", clrDarkSlateGray);
      }
      ChartRedraw(m_chart);
   }

   double SymbolToday(const string symbol)
   {
      double sum = 0.0;
      for(int k = 0; k < HistoryDealsTotal(); k++)
      {
         ulong deal = HistoryDealGetTicket(k);
         if(HistoryDealGetString(deal, DEAL_SYMBOL) != symbol) continue;
         sum += HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_SWAP) +
                HistoryDealGetDouble(deal, DEAL_COMMISSION) + HistoryDealGetDouble(deal, DEAL_FEE);
      }
      for(int k = 0; k < PositionsTotal(); k++)
         if(PositionGetTicket(k) != 0 && PositionGetString(POSITION_SYMBOL) == symbol)
            sum += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      return sum;
   }

   void DayBox(const int x, const int y, const double total)
   {
      color c = total < 0.0 ? clrRed : clrLime;
      Button("daybox", x, y, "DAY P/L " + (total >= 0.0 ? "+" : "") + DoubleToString(total, 2), clrBlack);
      string id = string(MAT_PREFIX) + "daybox";
      ObjectSetInteger(m_chart, id, OBJPROP_XSIZE, 220);
      ObjectSetInteger(m_chart, id, OBJPROP_YSIZE, 28);
      ObjectSetInteger(m_chart, id, OBJPROP_FONTSIZE, 11);
      ObjectSetInteger(m_chart, id, OBJPROP_COLOR, c);
      ObjectSetInteger(m_chart, id, OBJPROP_BORDER_COLOR, c);
   }

   void ToggleDiag()
   {
      m_diag = !m_diag;
      m_diagTime = 0;
      m_stopShown = "";
      ObjectsDeleteAll(m_chart, MAT_PREFIX);
   }

   void RenderDiag(CMarketScanner &scanner, CTradeManager &trader)
   {
      if(m_diagTime != 0 && GetTickCount() - m_diagTime < 2000) return;
      m_diagTime = GetTickCount();
      int rows = scanner.Count();
      Background(90 + rows * 34);
      Cell("title", 12, 24, "DIAGNOSTICS - estimate at current price with swing stop", clrGold);
      int x[10] = {12, 130, 190, 270, 360, 440, 520, 620, 730, 850};
      string head[10] = {"Symbol", "Lot", "Risk $", "Margin $", "Now %", "After %", "Min / Step",
                         "Tick size", "Tick value", "Result"};
      for(int c = 0; c < 10; c++) Cell("dh" + IntegerToString(c), x[c], 44, head[c], clrSilver);
      for(int r = 0; r < rows * 2; r++)
      {
         SInstrumentState s;
         if(!scanner.Get(r / 2, s) || !s.symbolValid) continue;
         int d = r % 2 == 0 ? 1 : -1;
         string v[];
         trader.Diagnose(s, d, v);
         string row = "d" + IntegerToString(r) + "c";
         Cell(row + "0", x[0], 62 + r * 17, s.cfg.symbol + (d > 0 ? " BUY" : " SELL"), clrWhite);
         for(int c = 1; c < 10; c++)
            Cell(row + IntegerToString(c), x[c], 62 + r * 17, v[c - 1], clrWhite);
      }
      Button("diag", 12, 66 + rows * 34, "BACK", clrDarkSlateGray);
      ChartRedraw(m_chart);
   }

   void Render(CMarketScanner &scanner, const bool connected, const datetime serverTime,
               const string risk, const int riskLevel,
               CTradeManager &trader)
   {
      int rows = scanner.Count();
      double today = AccountInfoDouble(ACCOUNT_EQUITY) - trader.DayBase();
      datetime until = 0;
      if(m_small)
      {
         Background(116);
         ObjectSetInteger(m_chart, string(MAT_PREFIX) + "bg", OBJPROP_XSIZE, 440);
         Cell("title", 12, 24, StringSubstr(trader.Header(), 0, 45), clrGold);
         Cell("today", 12, 42, StringSubstr(trader.TodayLine(), 0, 63), today < 0.0 ? clrTomato : clrLime);
         Button("size", 12, 60, "SHOW PANEL", clrDarkSlateGray);
         DayBox(12, 84, today);
         ChartRedraw(m_chart);
         return;
      }
      if(m_form) { RenderForm(scanner, trader); return; }
      if(m_diag) { RenderDiag(scanner, trader); return; }
      Background(190 + rows * 34);
      Cell("risk", 12, 66 + rows * 17, risk, riskLevel == 2 ? clrRed : (riskLevel == 1 ? clrOrange : clrWhite));
      Cell("day", 12, 83 + rows * 17, trader.DayLine(), clrSilver);
      Cell("today", 12, 150 + rows * 34 + 20, StringSubstr(trader.TodayLine(), 0, 63), today < 0.0 ? clrTomato : clrLime);
      DayBox(320, 108 + rows * 17, today);
      Button("news", 990, 80 + rows * 17, "NEWS TIMES", clrDarkGoldenrod);
      Button("size", 750, 80 + rows * 17, "MINIMIZE", clrDarkSlateGray);
      Button("diag", 870, 80 + rows * 17, "DIAGNOSTICS", clrDarkSlateGray);
      for(int r = 0; r < rows; r++)
      {
         SInstrumentState t;
         if(!scanner.Get(r, t)) continue;
         Cell("n" + IntegerToString(r), 12, 140 + (rows + r) * 17, StringSubstr(t.cfg.symbol + ": " + trader.NoteText(r), 0, 63), clrSilver);
      }
      Button("trade", 320, 80 + rows * 17, trader.Armed() ? "STOP TRADING" : "START TRADING",
             trader.Armed() ? clrFireBrick : clrGreen);
      Button("pause", 440, 80 + rows * 17, trader.Paused() ? "ALLOW ENTRIES" : "NO NEW ENTRY", clrDarkSlateGray);
      Cell("stoplabel", 560, 83 + rows * 17, "Daily stop $", clrWhite);
      StopBox(650, 80 + rows * 17, DoubleToString(trader.DayStop(), 2));
      Cell("title", 12, 24, StringSubstr(trader.Header(), 0, 45), clrGold);
      Cell("conn", 312, 24, (connected ? "BROKER CONNECTED  " : "BROKER OFFLINE  ") +
           TimeToString(serverTime, TIME_DATE|TIME_SECONDS), connected ? clrLime : clrRed);

      string head[MAT_COLUMNS] = {"Symbol", "Bid", "Ask", "Spread", "Signal / target", "Close", "AMA",
                                  "vs AMA", "AMA chk", "Lot", "Status", "Last signal", "Today P/L"};
      for(int c = 0; c < MAT_COLUMNS; c++)
         Cell("h" + IntegerToString(c), ColumnX(c), 44, head[c], clrSilver);

      HistorySelect(TimeTradeServer() - TimeTradeServer() % 86400, TimeTradeServer() + 60);
      for(int r = 0; r < rows; r++)
      {
         SInstrumentState s;
         if(!scanner.Get(r, s)) continue;
         if(g_news.BlockedUntil(s.cfg.symbol) > until) until = g_news.BlockedUntil(s.cfg.symbol);
         string v[MAT_COLUMNS];
         for(int c = 0; c < MAT_COLUMNS; c++) v[c] = "-";
         v[0] = s.cfg.symbol;
         if(s.bid > 0.0)
         {
            v[1] = DoubleToString(s.bid, s.digits);
            v[2] = DoubleToString(s.ask, s.digits);
            v[3] = DoubleToString(s.spreadPoints, 0);
         }
         v[4] = (s.hasM1 ? TimeToString(s.m1.time, TIME_MINUTES) : "-") + " / " +
                (s.hasM30 ? TimeToString(s.m30.time, TIME_MINUTES) : "-");
         if(s.hasM1)
         {
            v[5] = DoubleToString(s.m1.close, s.digits);
            v[6] = DoubleToString(s.ama, s.digits);
            v[7] = RelationText(s.relation);
         }
         v[8] = CheckText(s.amaCheck);
         v[9] = (s.cfg.lot >= 0.0 ? DoubleToString(s.cfg.lot, 2) + " " : "") + s.lotStatus;
         v[10] = StringSubstr(s.status, 0, 27);
         v[11] = s.lastSignal;
         double pl = SymbolToday(s.cfg.symbol);
         v[12] = (pl > 0.0 ? "+" : "") + DoubleToString(pl, 2);

         color clr = clrWhite;
         if(!s.cfg.enabled) clr = clrGray;
         else if(!s.symbolValid || s.amaCheck == CHECK_MISMATCH) clr = clrTomato;
         for(int c = 0; c < MAT_COLUMNS; c++)
            Cell("r" + IntegerToString(r) + "c" + IntegerToString(c), ColumnX(c), 62 + r * 17, v[c], c == 12 && pl != 0.0 ? (pl > 0.0 ? clrLime : clrTomato) : clr);
      }
      Cell("limits", 560, 140 + rows * 17, trader.LimitLine(), clrWhite);
      Cell("newsnow", 560, 118 + rows * 17, until == 0 ? "" : "NEWS TIME until " + TimeToString(until, TIME_MINUTES) +
           (trader.Armed() ? " - trades closed" : " - trading is OFF, nothing closed"), clrOrange);
      ChartRedraw(m_chart);
   }

   void Destroy()
   {
      ObjectsDeleteAll(m_chart, MAT_PREFIX);
      ChartSetInteger(m_chart, CHART_FOREGROUND, m_foreground);
      ChartRedraw(m_chart);
   }
};

input group "Trading mode"
input bool          InpTesterTrade   = false;
input double        InpAutoBuffer    = 1.0;
input long          InpMagic         = 5020250;

input bool   InpManageManual        = true;

input bool   InpFirstOrderWins      = true;

input group "Type of time"
input ENUM_TIMEFRAMES InpSignalTF   = PERIOD_M1;
input int    InpTargetMinutes       = 30;

input group "Daily activity limits"
input int    InpMaxTradesDay        = 150;
input int    InpMaxRequestsDay      = 1500;
input int    InpHardRequestsDay     = 1800;

input group "Risk per trade"
input bool   InpAutoLot             = true;
input double InpRiskPct             = 0.30;
input double InpMaxRiskPct          = 0.35;
input double InpCommissionPerLot    = 7.0;
input bool   InpMinLotOverCap       = false;

input group "Positions"
input int    InpMaxPositions        = 4;
input int    InpMaxTotalPositions   = 20;

input group "Stop loss and take profit (swing settings are provisional)"
input int    InpM1SwingLeft         = 2;
input int    InpM1SwingRight        = 2;
input int    InpM30SwingLeft        = 2;
input int    InpM30SwingRight       = 2;
input int    InpM30Bars             = 500;
input double InpMinRR               = 1.5;
input bool   InpTpPatternOnly       = false;
input double InpFallbackRR          = 2.0;

input group "Orders and limits"
input double InpTargetClosePct      = 50.0;
input double InpTrailKeepPct        = 70.0;
input int    InpOpenDelayMin        = 5;
input double InpBreakEvenPct        = 80.0;
input int    InpPendingExpiryBars   = 0;
input int    InpSessionStartHour    = 0;
input int    InpSessionEndHour      = 24;
input int    InpDeviationPoints     = 100;
input double InpMarginEntryPct      = 70.0;
input double InpDailyLossPct        = 3.2;
input double InpExtraDailyLossPct     = 0.0;
input double InpOverallLossPct   = 0.0;

input group "Instruments"
input string InpConfigFile          = "MT5AutoTrader\\instruments.csv";

input group "AMA (from your chart template - do not change)"
input int                InpAmaPeriod     = 50;
input int                InpAmaFast       = 2;
input int                InpAmaSlow       = 30;
input ENUM_APPLIED_PRICE InpAmaPrice      = PRICE_CLOSE;
input bool               InpAllowAmaChange= false;

input group "AMA verification"
input string InpReferenceIndicator  = "";
input int    InpCompareBars         = 200;
input double InpAmaTolerancePoints  = 0.1;

input group "Entry signals"
input int    InpTrendCandles        = 0;
input bool   InpEntryFromClose      = false;
input int    InpHistoryBars         = 3000;

input group "Account"
input double InpInitialCapital      = 0.0;
input double InpMarginWarnPct       = 70.0;
input double InpMarginHardPct       = 80.0;
input double InpFloatingLossPct     = 0.0;

input group "Scanner"
input int    InpScanMilliseconds    = 500;
input int    InpMinHistoryBars      = 2000;
input int    InpStaleTickSeconds    = 120;
input bool   InpLogBars             = true;

CTradeLogger      g_logger;
CInstrumentConfig g_config;
CMarketDataEngine g_data;
CAMAEngine        g_ama;
CLotSizeManager   g_lots;
CMarketScanner    g_scanner;
CDashboardPanel   g_panel;
CComplianceMonitor g_compliance;
CTradeManager     g_trader;

int OnInit()
{
   g_logger.Init();

   bool standard = (InpAmaPeriod == 50 && InpAmaFast == 2 && InpAmaSlow == 30 && InpAmaPrice == PRICE_CLOSE);
   if(!standard && !InpAllowAmaChange)
   {
      g_logger.Event("ERROR", "", "AMA inputs differ from 50/2/30/Close. Set InpAllowAmaChange=true only if intended.");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpAmaPeriod < 1 || InpAmaFast < 1 || InpAmaSlow <= InpAmaFast || InpCompareBars < 10 ||
      InpScanMilliseconds < 200 || InpMinHistoryBars < InpAmaPeriod + InpCompareBars ||
      InpAmaTolerancePoints < 0.0 || InpStaleTickSeconds < 1)
   {
      g_logger.Event("ERROR", "", "Invalid input values. Scan interval >= 200 ms; MinHistoryBars >= AMA period + CompareBars.");
      return INIT_PARAMETERS_INCORRECT;
   }

   if(InpTrendCandles < 0 ||
      InpHistoryBars < 10 || InpInitialCapital < 0.0 || InpFloatingLossPct < 0.0 ||
      InpMarginWarnPct <= 0.0 || InpMarginHardPct > 80.0 || InpMarginWarnPct >= InpMarginHardPct)
   {
      g_logger.Event("ERROR", "", "Invalid signal or account inputs. Margin ceiling cannot exceed 80.");
      return INIT_PARAMETERS_INCORRECT;
   }
   if(InpMaxPositions < 1 || InpMaxTotalPositions < 1 || InpM1SwingLeft < 1 || InpM1SwingRight < 1 ||
      InpM30SwingLeft < 1 || InpM30SwingRight < 1 || InpM30Bars < 10 || InpMinRR <= 0.0 ||
      InpPendingExpiryBars < 0 ||
      InpSessionStartHour < 0 || InpSessionStartHour > 23 || InpSessionEndHour < 1 || InpSessionEndHour > 24 ||
      InpMarginEntryPct <= 0.0 || InpMarginEntryPct > InpMarginHardPct || InpDailyLossPct <= 0.0 ||
      InpDailyLossPct > 3.2 || InpExtraDailyLossPct < 0.0 || InpOverallLossPct < 0.0 || InpDeviationPoints < 0 || InpAutoBuffer < 0.0 || InpBreakEvenPct < 0.0 || InpBreakEvenPct > 100.0 || InpTargetClosePct < 0.0 || InpTargetClosePct >= 100.0 ||
      InpFallbackRR < InpMinRR || InpTrailKeepPct <= 0.0 || InpTrailKeepPct >= 100.0 || InpOpenDelayMin < 0 || InpOpenDelayMin > 240 ||
      InpRiskPct <= 0.0 || InpRiskPct > InpMaxRiskPct || InpMaxRiskPct > 0.35 || InpCommissionPerLot < 0.0)
   {
      g_logger.Event("ERROR", "", "Invalid trading inputs. Daily loss cannot exceed 3.2, margin cannot exceed 80.");
      return INIT_PARAMETERS_INCORRECT;
   }
   g_compliance.Init(InpInitialCapital, InpMarginWarnPct, InpMarginHardPct, InpFloatingLossPct);

   SInstrumentConfig list[];
   if(!g_config.Load(InpConfigFile, list, g_logger))
      return INIT_FAILED;

   if(InpSignalTF == PERIOD_CURRENT || PeriodSeconds(InpSignalTF) > 14400 || InpTargetMinutes > 1440 ||
      InpTargetMinutes * 60 <= PeriodSeconds(InpSignalTF))
   {
      g_logger.Event("ERROR", "", "Type of time: signal chart up to H4; target minutes larger than it, at most 1440.");
      return INIT_PARAMETERS_INCORRECT;
   }
   g_signalTF = InpSignalTF;
   g_targetMinutes = InpTargetMinutes;
   if(InpMaxTradesDay < 1 || InpMaxRequestsDay < 1 || InpHardRequestsDay < InpMaxRequestsDay)
   {
      g_logger.Event("ERROR", "", "Daily activity limits: values above 0, hard requests not below max requests.");
      return INIT_PARAMETERS_INCORRECT;
   }
   g_autoLot = InpAutoLot;
   if(InpAutoLot)
      for(int i = 0; i < ArraySize(list); i++) list[i].lot = -1.0;

   g_ama.Init(InpAmaPeriod, InpAmaFast, InpAmaSlow, InpAmaPrice, InpReferenceIndicator,
              InpCompareBars, InpAmaTolerancePoints);
   g_scanner.Init(list, g_data, g_ama, g_lots, g_logger, InpMinHistoryBars, InpStaleTickSeconds, InpLogBars,
                  InpTrendCandles, InpEntryFromClose, InpHistoryBars);

   STradeSettings t;
   t.testerTrade = InpTesterTrade;       t.magic = InpMagic;
   t.autoBuffer = InpAutoBuffer;
   t.maxPositions = InpMaxPositions;
   t.maxTotal = InpMaxTotalPositions;    t.marginEntryPct = InpMarginEntryPct;
   t.marginHardPct = InpMarginHardPct;   t.capital = InpInitialCapital;
   t.dailyLossPct = InpDailyLossPct;     t.extraDailyPct = InpExtraDailyLossPct;
   t.overallPct = InpOverallLossPct; t.floatingPct = InpFloatingLossPct;
   t.m1Left = InpM1SwingLeft;            t.m1Right = InpM1SwingRight;
   t.m30Left = InpM30SwingLeft;          t.m30Right = InpM30SwingRight;
   t.m30Bars = InpM30Bars;               t.minRR = InpMinRR;
   t.fallbackRR = InpFallbackRR;
   t.trailKeepPct = InpTrailKeepPct;
   t.openDelayMin = InpOpenDelayMin;
   t.autoLot = InpAutoLot;               t.riskPct = InpRiskPct;
   t.maxRiskPct = InpMaxRiskPct;         t.commissionPerLot = InpCommissionPerLot;
   t.minLotOverCap = InpMinLotOverCap;
   t.manageManual = InpManageManual;
   t.maxTrades = InpMaxTradesDay;        t.maxRequests = InpMaxRequestsDay;
   t.hardRequests = InpHardRequestsDay;
   t.firstOrderWins = InpFirstOrderWins;
   t.patternOnly = InpTpPatternOnly;             t.expiryBars = InpPendingExpiryBars;
   t.sessionStart = InpSessionStartHour; t.sessionEnd = InpSessionEndHour;
   t.deviation = InpDeviationPoints;
   t.breakEvenPct = InpBreakEvenPct;
   t.targetClosePct = InpTargetClosePct;
   g_trader.Init(t, g_scanner.Count());

   g_news.Load();
   g_panel.Init(ChartID());
   if(!EventSetMillisecondTimer(InpScanMilliseconds))
   {
      g_logger.Event("ERROR", "", "Timer could not be started, error " + IntegerToString(GetLastError()));
      return INIT_FAILED;
   }
   g_logger.Event("INFO", "", "Started. " + g_trader.Header());
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   g_scanner.Release(g_ama);
   g_panel.Destroy();
   g_trader.RemoveTargetLines();
   g_logger.Event("INFO", "", "Stopped, reason code " + IntegerToString(reason));
}

void OnTimer()
{
   g_scanner.Scan(g_data, g_ama, g_lots, g_logger);
   g_news.Purge();
   g_trader.Update(g_logger);
   g_trader.NewsFlatten(g_logger);
   for(int i = 0; i < g_scanner.Count(); i++)
   {
      SInstrumentState state;
      if(!g_scanner.Get(i, state)) continue;
      SSignal signal;
      if(g_scanner.TakeSignal(i, signal)) g_trader.OnSignal(i, state, signal, g_logger);
      g_trader.Manage(i, state, g_logger);
   }
   g_trader.DrawTargets();
   g_compliance.SetCapital(g_trader.Capital());
   g_compliance.Update(g_logger);
   g_panel.Render(g_scanner, (bool)TerminalInfoInteger(TERMINAL_CONNECTED), TimeTradeServer(),
                  g_compliance.Line, g_compliance.Level, g_trader);
}

void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id == CHARTEVENT_OBJECT_ENDEDIT && sparam == string(MAT_PREFIX) + "daystop")
   {
      g_trader.SetDayStop(StringToDouble(ObjectGetString(0, sparam, OBJPROP_TEXT)), g_logger);
      g_panel.RefreshStopBox();
   }
   if(id != CHARTEVENT_OBJECT_CLICK) return;
   string prefix = MAT_PREFIX;
   if(StringFind(sparam, prefix) != 0) return;
   if(!g_panel.Click(StringSubstr(sparam, StringLen(prefix)), g_scanner, g_trader, g_logger) &&
      sparam == prefix + "trade") g_trader.StopTrading(g_logger);
   if(sparam == prefix + "size") g_panel.ToggleSize();
   if(sparam == prefix + "diag") g_panel.ToggleDiag();
   if(sparam == prefix + "pause") g_trader.TogglePause(g_logger);
}

void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD) g_trader.LogDeal(trans.deal, g_logger);
}
