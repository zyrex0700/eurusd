#property strict
#property description "EURUSD M5 Multi-Strategy Expert Advisor (Mean Reversion, Trend Pullback, ORB, Liquidity Sweep)"
#property version   "1.00"

#include <Trade/Trade.mqh>

CTrade trade;

//============================== Inputs ==============================
input string InpSymbol                   = "EURUSD";
input ENUM_TIMEFRAMES InpTimeframe       = PERIOD_M5;
input int    InpMagic                    = 5052026;

input double InpRiskPerTradePct          = 0.50;   // 0.25 to 0.50 for high-frequency styles
input double InpDailyLossLimitPct        = 2.00;   // stop trading for day after this drawdown (equity vs day start)
input int    InpMaxTradesPerDay          = 12;
input bool   InpAllowOnlyOnePosition     = true;

input bool   InpUseSessionFilter         = true;
input int    InpServerUtcOffsetHours     = 0;      // server_time = UTC + offset

input int    InpLiquidStartUTC_Hour      = 12;     // e.g. London-NY overlap rough UTC window
input int    InpLiquidStartUTC_Min       = 0;
input int    InpLiquidEndUTC_Hour        = 16;
input int    InpLiquidEndUTC_Min         = 30;

input int    InpQuietStartUTC_Hour       = 1;      // calmer session window for mean reversion
input int    InpQuietStartUTC_Min        = 0;
input int    InpQuietEndUTC_Hour         = 7;
input int    InpQuietEndUTC_Min          = 0;

input bool   InpUseNewsFilter            = true;   // manual calendar blackout list
input string InpNewsTimesServerCSV       = "";    // "2026.02.17 16:30;2026.02.17 22:00"
input int    InpNewsBlackoutMinutes      = 15;

input bool   InpEnableMeanReversion      = true;
input bool   InpEnableTrendPullback      = true;
input bool   InpEnableOpenRangeBreakout  = true;
input bool   InpEnableLiquiditySweep     = true;

// Mean Reversion
input int    InpMR_BBandsPeriod          = 20;
input double InpMR_BBandsDev             = 2.0;
input int    InpMR_RSI_Period            = 14;
input int    InpMR_ADX_Period            = 14;
input double InpMR_ADX_Max               = 20.0;
input double InpMR_SL_ATR_Mult           = 0.20;
input int    InpMR_TimeStopBars          = 10;
input double InpMR_TP2_R                 = 1.2;

// Trend Pullback
input int    InpTP_EMA_Fast              = 20;
input int    InpTP_EMA_Mid               = 50;
input int    InpTP_EMA_Slow              = 200;
input int    InpTP_RSI_Period            = 14;
input int    InpTP_ATR_Period            = 14;
input double InpTP_RSI_LongMin           = 45.0;
input double InpTP_RSI_ShortMax          = 55.0;
input double InpTP_SL_ATR_Mult           = 0.30;
input double InpTP_TargetR               = 1.5;

// Open Range Breakout
input int    InpORB_RangeMinutes         = 30;
input double InpORB_BreakoutATRFrac      = 0.10;
input double InpORB_BodyRatioMin         = 0.60;
input double InpORB_TP1_R                = 1.0;
input double InpORB_TP2_R                = 2.0;

// Liquidity Sweep
input int    InpLS_LookbackBars          = 12;     // 60 minutes on M5
input double InpLS_WickToBodyMinRatio    = 1.0;
input double InpLS_SL_ATR_Mult           = 0.20;
input double InpLS_TP2_R                 = 1.5;

// Common management
input int    InpATR_Period_Common        = 14;
input bool   InpUseBreakEven             = true;
input double InpBreakEvenAtR             = 1.0;
input bool   InpUseATRTrailing           = true;
input double InpATRTrailMult             = 1.0;
input double InpScaleOutPctAtTP1         = 40.0;

//============================== Globals ==============================
int hEMA_Fast=-1, hEMA_Mid=-1, hEMA_Slow=-1;
int hRSI=-1, hATR=-1, hADX=-1, hBands=-1;
int hATR_Common=-1;

datetime g_lastBarTime=0;
datetime g_newsTimes[];

int g_dayOfYear=-1;
double g_dayStartEquity=0.0;
int g_tradesToday=0;

// ORB state
int g_orbDay=-1;
double g_orbHigh=-DBL_MAX;
double g_orbLow=DBL_MAX;
bool g_orbReady=false;

// position state cache
struct PositionState
{
   ulong ticket;
   datetime entryTime;
   double entryPrice;
   double sl;
   double tp1;
   double tp2;
   double initRisk;
   bool tp1Done;
   string strategy;
};
PositionState g_pos={0,0,0,0,0,0,0,false,""};

//============================== Helpers ==============================
int UtcMinutesFromServer(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   int h=dt.hour-InpServerUtcOffsetHours;
   while(h<0) h+=24;
   while(h>=24) h-=24;
   return h*60+dt.min;
}

bool InWindowUTC(datetime t, int sh, int sm, int eh, int em)
{
   int nowm=UtcMinutesFromServer(t);
   int start=sh*60+sm;
   int end=eh*60+em;
   if(start<=end)
      return (nowm>=start && nowm<=end);
   return (nowm>=start || nowm<=end);
}

bool IsLiquidWindow(datetime t)
{
   return InWindowUTC(t, InpLiquidStartUTC_Hour, InpLiquidStartUTC_Min, InpLiquidEndUTC_Hour, InpLiquidEndUTC_Min);
}

bool IsQuietWindow(datetime t)
{
   return InWindowUTC(t, InpQuietStartUTC_Hour, InpQuietStartUTC_Min, InpQuietEndUTC_Hour, InpQuietEndUTC_Min);
}

void ParseNewsTimes()
{
   ArrayResize(g_newsTimes, 0);
   string s=InpNewsTimesServerCSV;
   StringTrimLeft(s);
   StringTrimRight(s);
   if(s=="") return;

   string parts[];
   int n=StringSplit(s, ';', parts);
   for(int i=0;i<n;i++)
   {
      string p=parts[i];
      StringTrimLeft(p);
      StringTrimRight(p);
      if(p=="") continue;
      datetime d=StringToTime(p);
      if(d>0)
      {
         int sz=ArraySize(g_newsTimes);
         ArrayResize(g_newsTimes, sz+1);
         g_newsTimes[sz]=d;
      }
   }
}

bool IsNewsBlackout(datetime now)
{
   if(!InpUseNewsFilter) return false;
   int n=ArraySize(g_newsTimes);
   if(n<=0) return false;

   long bw=InpNewsBlackoutMinutes*60;
   for(int i=0;i<n;i++)
   {
      long diff=(long)MathAbs((long)(now-g_newsTimes[i]));
      if(diff<=bw) return true;
   }
   return false;
}

void RefreshDayState(datetime now)
{
   MqlDateTime dt;
   TimeToStruct(now, dt);
   if(dt.day_of_year!=g_dayOfYear)
   {
      g_dayOfYear=dt.day_of_year;
      g_dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
      g_tradesToday=0;
   }
}

bool DailyLossLimitHit()
{
   if(g_dayStartEquity<=0.0) return false;
   double eq=AccountInfoDouble(ACCOUNT_EQUITY);
   double ddPct=(g_dayStartEquity-eq)/g_dayStartEquity*100.0;
   return ddPct>=InpDailyLossLimitPct;
}

bool IsNewBar()
{
   datetime t=iTime(InpSymbol, InpTimeframe, 0);
   if(t<=0) return false;
   if(t!=g_lastBarTime)
   {
      g_lastBarTime=t;
      return true;
   }
   return false;
}

double GetBufferValue(int handle, int bufferIndex, int shift)
{
   double tmp[];
   if(CopyBuffer(handle, bufferIndex, shift, 1, tmp)!=1)
      return EMPTY_VALUE;
   return tmp[0];
}

bool GetRates(int count, MqlRates &rates[])
{
   ArraySetAsSeries(rates, true);
   int copied=CopyRates(InpSymbol, InpTimeframe, 0, count, rates);
   return copied==count;
}

bool HasOpenPosition()
{
   if(!PositionSelect(InpSymbol)) return false;
   long magic=(long)PositionGetInteger(POSITION_MAGIC);
   return magic==InpMagic;
}

bool LoadPositionState()
{
   if(!PositionSelect(InpSymbol)) return false;
   long magic=(long)PositionGetInteger(POSITION_MAGIC);
   if(magic!=InpMagic) return false;

   g_pos.ticket=(ulong)PositionGetInteger(POSITION_TICKET);
   g_pos.entryTime=(datetime)PositionGetInteger(POSITION_TIME);
   g_pos.entryPrice=PositionGetDouble(POSITION_PRICE_OPEN);
   g_pos.sl=PositionGetDouble(POSITION_SL);
   g_pos.tp2=PositionGetDouble(POSITION_TP);
   if(g_pos.initRisk<=0)
   {
      if((ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE)==POSITION_TYPE_BUY)
         g_pos.initRisk=MathMax(0.0, g_pos.entryPrice-g_pos.sl);
      else
         g_pos.initRisk=MathMax(0.0, g_pos.sl-g_pos.entryPrice);
   }
   return true;
}

double NormalizeVolume(double vol)
{
   double vmin=SymbolInfoDouble(InpSymbol, SYMBOL_VOLUME_MIN);
   double vmax=SymbolInfoDouble(InpSymbol, SYMBOL_VOLUME_MAX);
   double step=SymbolInfoDouble(InpSymbol, SYMBOL_VOLUME_STEP);
   if(step<=0) step=0.01;
   vol=MathMax(vmin, MathMin(vmax, vol));
   vol=MathFloor(vol/step)*step;
   return NormalizeDouble(vol, 2);
}

double CalcVolumeByRisk(double entry, double sl)
{
   double riskPct=InpRiskPerTradePct/100.0;
   double riskMoney=AccountInfoDouble(ACCOUNT_EQUITY)*riskPct;
   if(riskMoney<=0) return 0.0;

   double tickValue=SymbolInfoDouble(InpSymbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize=SymbolInfoDouble(InpSymbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickValue<=0 || tickSize<=0) return 0.0;

   double dist=MathAbs(entry-sl);
   if(dist<=_Point) return 0.0;

   double moneyPerLot=(dist/tickSize)*tickValue;
   if(moneyPerLot<=0) return 0.0;

   return NormalizeVolume(riskMoney/moneyPerLot);
}

bool PlaceTrade(bool isBuy, double sl, double tp2, double tp1, string strategyTag)
{
   double ask=SymbolInfoDouble(InpSymbol, SYMBOL_ASK);
   double bid=SymbolInfoDouble(InpSymbol, SYMBOL_BID);
   double entry=isBuy?ask:bid;

   double vol=CalcVolumeByRisk(entry, sl);
   if(vol<=0) return false;

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(20);

   bool ok=false;
   if(isBuy)
      ok=trade.Buy(vol, InpSymbol, 0.0, sl, tp2, strategyTag);
   else
      ok=trade.Sell(vol, InpSymbol, 0.0, sl, tp2, strategyTag);

   if(!ok) return false;

   g_pos.ticket=0;
   if(PositionSelect(InpSymbol))
   {
      g_pos.ticket=(ulong)PositionGetInteger(POSITION_TICKET);
      g_pos.entryTime=(datetime)PositionGetInteger(POSITION_TIME);
      g_pos.entryPrice=PositionGetDouble(POSITION_PRICE_OPEN);
      g_pos.sl=sl;
      g_pos.tp1=tp1;
      g_pos.tp2=tp2;
      g_pos.initRisk=MathAbs(g_pos.entryPrice-sl);
      g_pos.tp1Done=false;
      g_pos.strategy=strategyTag;
   }

   g_tradesToday++;
   return true;
}

void ManageOpenPosition()
{
   if(!LoadPositionState()) return;

   ENUM_POSITION_TYPE ptype=(ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   double volume=PositionGetDouble(POSITION_VOLUME);
   double current=(ptype==POSITION_TYPE_BUY)?SymbolInfoDouble(InpSymbol,SYMBOL_BID):SymbolInfoDouble(InpSymbol,SYMBOL_ASK);

   if(g_pos.initRisk<=_Point) return;

   double rMultiple=(ptype==POSITION_TYPE_BUY)?(current-g_pos.entryPrice)/g_pos.initRisk:(g_pos.entryPrice-current)/g_pos.initRisk;

   // Scale-out at TP1
   if(!g_pos.tp1Done && g_pos.tp1>0)
   {
      bool hit=(ptype==POSITION_TYPE_BUY)?(current>=g_pos.tp1):(current<=g_pos.tp1);
      if(hit)
      {
         double closeVol=NormalizeVolume(volume*(InpScaleOutPctAtTP1/100.0));
         if(closeVol>0 && closeVol<volume)
            trade.PositionClosePartial(InpSymbol, closeVol);
         g_pos.tp1Done=true;
      }
   }

   // Break-even + costs
   if(InpUseBreakEven && rMultiple>=InpBreakEvenAtR)
   {
      double bePrice=g_pos.entryPrice;
      double spread=SymbolInfoDouble(InpSymbol, SYMBOL_ASK)-SymbolInfoDouble(InpSymbol, SYMBOL_BID);
      if(ptype==POSITION_TYPE_BUY) bePrice += spread;
      else bePrice -= spread;

      double currSL=PositionGetDouble(POSITION_SL);
      if((ptype==POSITION_TYPE_BUY && bePrice>currSL) || (ptype==POSITION_TYPE_SELL && bePrice<currSL))
         trade.PositionModify(InpSymbol, bePrice, PositionGetDouble(POSITION_TP));
   }

   // ATR trailing
   if(InpUseATRTrailing)
   {
      double atr=GetBufferValue(hATR_Common, 0, 1);
      if(atr!=EMPTY_VALUE && atr>0)
      {
         double trSL;
         if(ptype==POSITION_TYPE_BUY)
            trSL=current-InpATRTrailMult*atr;
         else
            trSL=current+InpATRTrailMult*atr;

         double currSL=PositionGetDouble(POSITION_SL);
         bool improve=(ptype==POSITION_TYPE_BUY)?(trSL>currSL):(trSL<currSL);
         if(improve)
            trade.PositionModify(InpSymbol, trSL, PositionGetDouble(POSITION_TP));
      }
   }

   // Time stop
   if(g_pos.entryTime>0)
   {
      int barsHeld=(int)((TimeCurrent()-g_pos.entryTime)/(PeriodSeconds(InpTimeframe)));
      int maxBars=InpMR_TimeStopBars;
      if(StringFind(g_pos.strategy, "MR")<0)
         maxBars=12;
      if(barsHeld>=maxBars)
         trade.PositionClose(InpSymbol);
   }
}

void UpdateORB(datetime now)
{
   MqlDateTime dt;
   TimeToStruct(now, dt);

   if(dt.day_of_year!=g_orbDay)
   {
      g_orbDay=dt.day_of_year;
      g_orbHigh=-DBL_MAX;
      g_orbLow=DBL_MAX;
      g_orbReady=false;
   }

   int nowM=UtcMinutesFromServer(now);
   int start=InpLiquidStartUTC_Hour*60+InpLiquidStartUTC_Min;
   int end=start+InpORB_RangeMinutes;

   MqlRates r[1];
   if(!GetRates(1,r)) return;

   if(nowM>=start && nowM<end)
   {
      g_orbHigh=MathMax(g_orbHigh, r[0].high);
      g_orbLow=MathMin(g_orbLow, r[0].low);
   }
   if(nowM>=end && g_orbHigh>-DBL_MAX/2 && g_orbLow<DBL_MAX/2)
      g_orbReady=true;
}

bool FilterCommon(datetime now)
{
   if(_Symbol!=InpSymbol) return false;
   if(_Period!=InpTimeframe) return false;

   RefreshDayState(now);
   if(DailyLossLimitHit()) return false;
   if(g_tradesToday>=InpMaxTradesPerDay) return false;
   if(IsNewsBlackout(now)) return false;

   if(InpAllowOnlyOnePosition && HasOpenPosition()) return false;
   return true;
}

//=========================== Strategy signals ===========================

bool SignalMeanReversion(bool &isBuy, double &sl, double &tp1, double &tp2)
{
   if(!InpEnableMeanReversion) return false;

   datetime now=TimeCurrent();
   if(InpUseSessionFilter && !IsQuietWindow(now)) return false;

   double adx=GetBufferValue(hADX,0,1);
   if(adx==EMPTY_VALUE || adx>=InpMR_ADX_Max) return false;

   MqlRates rr[3];
   if(!GetRates(3, rr)) return false;

   double upper=GetBufferValue(hBands,1,1);
   double middle=GetBufferValue(hBands,0,1);
   double lower=GetBufferValue(hBands,2,1);
   double rsi=GetBufferValue(hRSI,0,1);
   double atr=GetBufferValue(hATR,0,1);
   if(upper==EMPTY_VALUE || middle==EMPTY_VALUE || lower==EMPTY_VALUE || rsi==EMPTY_VALUE || atr==EMPTY_VALUE) return false;

   // Long setup: close below lower + RSI<30 + next bar rejection
   bool longSignal = (rr[1].close<lower && rsi<30.0 && (rr[0].close>rr[1].low || rr[0].close>rr[0].open));
   bool shortSignal= (rr[1].close>upper && rsi>70.0 && (rr[0].close<rr[1].high || rr[0].close<rr[0].open));

   if(!longSignal && !shortSignal) return false;

   if(longSignal)
   {
      isBuy=true;
      double swingLow=MathMin(rr[1].low, rr[2].low);
      sl=MathMin(rr[0].low-InpMR_SL_ATR_Mult*atr, swingLow-2*_Point);
      tp1=middle;
      tp2=rr[0].close + InpMR_TP2_R*MathAbs(rr[0].close-sl);
      return true;
   }

   isBuy=false;
   double swingHigh=MathMax(rr[1].high, rr[2].high);
   sl=MathMax(rr[0].high+InpMR_SL_ATR_Mult*atr, swingHigh+2*_Point);
   tp1=middle;
   tp2=rr[0].close - InpMR_TP2_R*MathAbs(sl-rr[0].close);
   return true;
}

bool SignalTrendPullback(bool &isBuy, double &sl, double &tp1, double &tp2)
{
   if(!InpEnableTrendPullback) return false;

   datetime now=TimeCurrent();
   if(InpUseSessionFilter && !IsLiquidWindow(now)) return false;

   MqlRates rr[3];
   if(!GetRates(3, rr)) return false;

   double emaFast=GetBufferValue(hEMA_Fast,0,1);
   double emaMid=GetBufferValue(hEMA_Mid,0,1);
   double emaSlow=GetBufferValue(hEMA_Slow,0,1);
   double rsi=GetBufferValue(hRSI,0,1);
   double atr=GetBufferValue(hATR,0,1);
   if(emaFast==EMPTY_VALUE || emaMid==EMPTY_VALUE || emaSlow==EMPTY_VALUE || rsi==EMPTY_VALUE || atr==EMPTY_VALUE) return false;

   bool upTrend = (emaFast>emaMid && rr[1].close>emaSlow);
   bool dnTrend = (emaFast<emaMid && rr[1].close<emaSlow);

   bool longSignal = upTrend && rr[1].low<=emaFast && rr[1].close>emaFast && rsi>InpTP_RSI_LongMin;
   bool shortSignal= dnTrend && rr[1].high>=emaFast && rr[1].close<emaFast && rsi<InpTP_RSI_ShortMax;

   if(!longSignal && !shortSignal) return false;

   if(longSignal)
   {
      isBuy=true;
      sl=MathMin(rr[1].low-InpTP_SL_ATR_Mult*atr, emaMid-0.2*atr);
      double risk=MathAbs(rr[1].close-sl);
      tp1=rr[1].close + 1.0*risk;
      tp2=rr[1].close + InpTP_TargetR*risk;
      return true;
   }

   isBuy=false;
   sl=MathMax(rr[1].high+InpTP_SL_ATR_Mult*atr, emaMid+0.2*atr);
   double risk=MathAbs(sl-rr[1].close);
   tp1=rr[1].close - 1.0*risk;
   tp2=rr[1].close - InpTP_TargetR*risk;
   return true;
}

bool SignalORB(bool &isBuy, double &sl, double &tp1, double &tp2)
{
   if(!InpEnableOpenRangeBreakout) return false;

   datetime now=TimeCurrent();
   if(InpUseSessionFilter && !IsLiquidWindow(now)) return false;
   if(!g_orbReady) return false;

   MqlRates rr[2];
   if(!GetRates(2, rr)) return false;

   double atr=GetBufferValue(hATR,0,1);
   if(atr==EMPTY_VALUE || atr<=0) return false;

   double body=MathAbs(rr[1].close-rr[1].open);
   double range=MathMax(_Point, rr[1].high-rr[1].low);
   double bodyRatio=body/range;
   if(bodyRatio<InpORB_BodyRatioMin) return false;

   double upTrigger=g_orbHigh+InpORB_BreakoutATRFrac*atr;
   double dnTrigger=g_orbLow-InpORB_BreakoutATRFrac*atr;

   bool longSignal = rr[1].close>upTrigger;
   bool shortSignal= rr[1].close<dnTrigger;
   if(!longSignal && !shortSignal) return false;

   if(longSignal)
   {
      isBuy=true;
      sl=MathMin(g_orbHigh, rr[1].low-atr);
      double risk=MathAbs(rr[1].close-sl);
      tp1=rr[1].close + InpORB_TP1_R*risk;
      tp2=rr[1].close + InpORB_TP2_R*risk;
      return true;
   }

   isBuy=false;
   sl=MathMax(g_orbLow, rr[1].high+atr);
   double risk=MathAbs(sl-rr[1].close);
   tp1=rr[1].close - InpORB_TP1_R*risk;
   tp2=rr[1].close - InpORB_TP2_R*risk;
   return true;
}

bool SignalLiquiditySweep(bool &isBuy, double &sl, double &tp1, double &tp2)
{
   if(!InpEnableLiquiditySweep) return false;

   datetime now=TimeCurrent();
   if(InpUseSessionFilter && !IsLiquidWindow(now)) return false;

   MqlRates rr[];
   int need=InpLS_LookbackBars+3;
   ArraySetAsSeries(rr,true);
   if(CopyRates(InpSymbol, InpTimeframe, 0, need, rr)!=need) return false;

   double atr=GetBufferValue(hATR,0,1);
   if(atr==EMPTY_VALUE || atr<=0) return false;

   double recentHigh=-DBL_MAX, recentLow=DBL_MAX;
   for(int i=2;i<need;i++)
   {
      recentHigh=MathMax(recentHigh, rr[i].high);
      recentLow=MathMin(recentLow, rr[i].low);
   }

   double wickUp=rr[1].high-MathMax(rr[1].open, rr[1].close);
   double wickDn=MathMin(rr[1].open, rr[1].close)-rr[1].low;
   double body=MathAbs(rr[1].close-rr[1].open);
   if(body<_Point) body=_Point;

   bool bearishSweep=(rr[1].high>recentHigh && rr[1].close<recentHigh && (wickUp/body)>=InpLS_WickToBodyMinRatio);
   bool bullishSweep=(rr[1].low<recentLow && rr[1].close>recentLow && (wickDn/body)>=InpLS_WickToBodyMinRatio);

   if(!bearishSweep && !bullishSweep) return false;

   double emaMid=GetBufferValue(hEMA_Fast,0,1);
   if(emaMid==EMPTY_VALUE) emaMid=rr[1].close;

   if(bullishSweep)
   {
      isBuy=true;
      sl=rr[1].low-InpLS_SL_ATR_Mult*atr;
      double risk=MathAbs(rr[1].close-sl);
      tp1=emaMid;
      tp2=rr[1].close + InpLS_TP2_R*risk;
      return true;
   }

   isBuy=false;
   sl=rr[1].high+InpLS_SL_ATR_Mult*atr;
   double risk=MathAbs(sl-rr[1].close);
   tp1=emaMid;
   tp2=rr[1].close - InpLS_TP2_R*risk;
   return true;
}

//============================== MT5 Events ==============================
int OnInit()
{
   if(_Symbol!=InpSymbol)
      Print("Attach this EA to ", InpSymbol, " chart.");
   if(_Period!=InpTimeframe)
      Print("Recommended timeframe: M5.");

   hEMA_Fast=iMA(InpSymbol, InpTimeframe, InpTP_EMA_Fast, 0, MODE_EMA, PRICE_CLOSE);
   hEMA_Mid =iMA(InpSymbol, InpTimeframe, InpTP_EMA_Mid,  0, MODE_EMA, PRICE_CLOSE);
   hEMA_Slow=iMA(InpSymbol, InpTimeframe, InpTP_EMA_Slow, 0, MODE_EMA, PRICE_CLOSE);

   hRSI=iRSI(InpSymbol, InpTimeframe, InpMR_RSI_Period, PRICE_CLOSE);
   hATR=iATR(InpSymbol, InpTimeframe, InpTP_ATR_Period);
   hATR_Common=iATR(InpSymbol, InpTimeframe, InpATR_Period_Common);
   hADX=iADX(InpSymbol, InpTimeframe, InpMR_ADX_Period);
   hBands=iBands(InpSymbol, InpTimeframe, InpMR_BBandsPeriod, 0, InpMR_BBandsDev, PRICE_CLOSE);

   if(hEMA_Fast<0 || hEMA_Mid<0 || hEMA_Slow<0 || hRSI<0 || hATR<0 || hADX<0 || hBands<0 || hATR_Common<0)
   {
      Print("Indicator initialization failed.");
      return INIT_FAILED;
   }

   ParseNewsTimes();
   RefreshDayState(TimeCurrent());
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(hEMA_Fast>=0) IndicatorRelease(hEMA_Fast);
   if(hEMA_Mid>=0)  IndicatorRelease(hEMA_Mid);
   if(hEMA_Slow>=0) IndicatorRelease(hEMA_Slow);
   if(hRSI>=0)      IndicatorRelease(hRSI);
   if(hATR>=0)      IndicatorRelease(hATR);
   if(hATR_Common>=0) IndicatorRelease(hATR_Common);
   if(hADX>=0)      IndicatorRelease(hADX);
   if(hBands>=0)    IndicatorRelease(hBands);
}

void OnTick()
{
   if(_Symbol!=InpSymbol || _Period!=InpTimeframe)
      return;

   datetime now=TimeCurrent();
   UpdateORB(now);

   if(HasOpenPosition())
      ManageOpenPosition();

   if(!IsNewBar())
      return;

   if(!FilterCommon(now))
      return;

   bool isBuy=false;
   double sl=0,tp1=0,tp2=0;

   // Priority: ORB -> Trend -> MR -> Liquidity Sweep
   if(SignalORB(isBuy, sl, tp1, tp2))
   {
      PlaceTrade(isBuy, sl, tp2, tp1, "ORB");
      return;
   }
   if(SignalTrendPullback(isBuy, sl, tp1, tp2))
   {
      PlaceTrade(isBuy, sl, tp2, tp1, "TP");
      return;
   }
   if(SignalMeanReversion(isBuy, sl, tp1, tp2))
   {
      PlaceTrade(isBuy, sl, tp2, tp1, "MR");
      return;
   }
   if(SignalLiquiditySweep(isBuy, sl, tp1, tp2))
   {
      PlaceTrade(isBuy, sl, tp2, tp1, "LS");
      return;
   }
}
