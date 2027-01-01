# Risk and return lab: lesson-risk-return

**Prepared:** 2026-12-31 03:30 UTC  
**Source:** `synthetic_market_data.csv`  
**Provenance:** Synthetic data built by fe-studio/examples/build_examples.py, seed 20261231, as of 2024-12-27. Not real market data.  
**Sample:** 2022-01-14 to 2024-12-27  
**Frequency:** weekly (52 periods per year; auto-detected from date spacing)  
**Method:** simple returns, arithmetic annualization, historical risk measures

> Educational analysis, not investment advice. Historical risk and return are sample estimates and do not predict future results. Read the data checks and assumptions before quoting a number.

## 1. The question

How did BALANCED, CORE_BOND, GROWTH behave over this sample after adjusting for risk, and how much confidence should a reader place in the comparison?

## 2. Short answer

- In this sample, GROWTH had the highest total return (99.7%) and CORE_BOND the lowest (6.8%).
- Using arithmetic annualized returns and a 2.0% risk-free rate, GROWTH had the highest Sharpe ratio (1.10). This is a historical estimate, not a forecast.
- CORE_BOND was the least volatile asset (3.3% annualized) and GROWTH the most volatile (21.4%).
- The deepest peak-to-trough fall was in GROWTH: 22.1% from 2024-05-10 to 2024-08-02.
- The highest pairwise correlation was BALANCED and GROWTH at 0.88; the lowest was CORE_BOND and GROWTH at 0.66. Correlation measures co-movement, not causation.
- For BALANCED, the estimated beta against MKT is 0.86 with R-squared 0.92. The market proxy explains 92% of its return variation in this sample.

## 3. Data checks

| Check | Result |
| --- | --- |
| Rows read | 156 |
| Rows used after cleaning | 155 returns from 156 complete rows |
| Date parsing | OK |
| Duplicate dates | None |
| Missing selected values | 0 row(s) contained missing values |
| Column type | BALANCED: price, CORE_BOND: price, GROWTH: price, MKT: price |
| Rows dropped for returns | 1 missing or edge row(s) dropped |
| Sample period | 2022-01-14 to 2024-12-27 |
| Frequency | weekly (52 periods per year) |
| Risk-free rate | 2.00% annual |
| Benchmark | MKT (aligned and excluded from assets) |

## 4. Assumptions

| Input | Value | Why it matters |
| --- | --- | --- |
| Provenance | Synthetic data built by fe-studio/examples/build_examples.py, seed 20261231, as of 2024-12-27. Not real market data. | Record source, retrieval date, as-of date, and whether prices are adjusted. A reproducible report needs more than a file name. |
| Return frequency | weekly (52 periods per year) | Sets annualization. It must match the spacing of the data. |
| Frequency source | auto-detected from date spacing | Shows whether the frequency came from the dates, an explicit setting, or a manual annualization override. |
| Return definition | Simple returns | Prices are converted with percentage changes. Log returns are not used. |
| Risk-free rate | 2.00% annual | Used in Sharpe, Sortino, and CAPM excess returns. |
| Annualized return in ratios | Arithmetic mean x periods | This is the convention used here. CAGR is reported separately. |
| Volatility | Sample standard deviation x sqrt(periods) | Uses ddof=1 and treats upside and downside movement alike. |
| VaR confidence | 95% | Historical one-period threshold; the holding period is one return interval. |
| Missing data | Rows with any selected missing value dropped | Keeps assets and benchmark aligned. No imputation or forward filling. |
| Benchmark | MKT | A benchmark is required for beta and CAPM. |
| Rolling window | 12 periods | Trailing window used in the volatility chart. |
| Column type: BALANCED | price | Price columns are converted to returns; return columns are used directly. |
| Column type: CORE_BOND | price | Price columns are converted to returns; return columns are used directly. |
| Column type: GROWTH | price | Price columns are converted to returns; return columns are used directly. |
| Column type: MKT | price | Price columns are converted to returns; return columns are used directly. |

## 5. Method

- **Simple return:** `r_t = P_t / P_(t-1) - 1`. The analysis does not use log returns.
- **Annualization:** `periods_per_year = 52`. Annualized return is `mean(r) x periods_per_year`. Annualized volatility is `std(r) x sqrt(periods_per_year)`.
- **Sharpe ratio:** `(annualized arithmetic return - risk-free rate) / annualized volatility`.
- **Sortino ratio:** excess return divided by annualized downside deviation, using the risk-free rate as the target.
- **Maximum drawdown:** largest peak-to-trough fall in the growth of 1 unit of currency, including the starting value.
- **Historical VaR:** the 5th percentile of one-period returns, reported as a positive loss. CVaR is the average loss beyond that threshold.
- **CAPM:** excess returns are regressed on benchmark excess returns. Beta is the slope. Alpha is the annualized intercept. R-squared is the squared correlation.

**Important convention:** CAGR is the return actually compounded over the sample. The arithmetic annualized return is used in Sharpe and Sortino because those ratios scale average period returns. They answer different questions.

## 6. Results

| Asset | Total return | CAGR | Ann. return (arith.) | Ann. vol. | Sharpe | Sortino | Max drawdown | VaR 95% (1-period loss) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| BALANCED | 30.59% | 9.40% | 9.95% | 14.13% | 0.56 | 0.87 | 19.03% | 2.90% |
| CORE_BOND | 6.79% | 2.24% | 2.26% | 3.26% | 0.08 | 0.11 | 3.98% | 0.71% |
| GROWTH | 99.70% | 26.22% | 25.52% | 21.42% | 1.10 | 1.85 | 22.14% | 3.94% |

A positive VaR loss number means the threshold was below zero. If it is 0.00%, the 5th percentile of this sample was positive.

### CAPM estimate

| Asset | Beta | Alpha (annualized) | R-squared | Observations |
| --- | --- | --- | --- | --- |
| BALANCED | 0.86 | 1.27% | 0.92 | 155 |
| CORE_BOND | 0.15 | -0.93% | 0.54 | 155 |
| GROWTH | 1.26 | 13.74% | 0.86 | 155 |

A beta of 1.2 means the asset historically moved about 1.2% with a 1% move in the market proxy, before fees and firm-specific news. A low R-squared means the market explains little of the asset's movement, so the one beta is imprecise. Alpha is a sample estimate, not proof of skill.

## 7. Figures

![Growth of 1 unit of currency. A rising line with a deep dip is a different experience from a smooth line with the same ending value.](figures/01_growth_of_1.svg)

![Drawdown from each asset's previous peak. The worst point is the largest peak-to-trough loss, not the same as volatility.](figures/02_drawdowns.svg)

![Risk-return map. The vertical axis is arithmetic annualized return and the horizontal axis is annualized volatility.](figures/03_risk_return.svg)

![Correlation matrix. Low or negative correlation is what makes diversification possible; it is not a causal claim.](figures/04_correlation.svg)

![Histogram of BALANCED period returns with the mean and the 5th percentile marked. The 5th percentile is the threshold used for historical VaR.](figures/05_return_distribution.svg)

![Rolling 12-period annualized volatility. The estimator itself moves through time.](figures/06_rolling_volatility.svg)

![CAPM scatter for BALANCED against MKT. The slope is beta. A wide cloud means the market explains little of the asset's movement.](figures/07_capm.svg)

## 8. How to read this

- Start with the question and sample window, not the Sharpe ranking.
- Compare return and risk on the same sample. A higher return with much higher volatility is not automatically better.
- Look at the drawdown chart for the path. Two assets can have the same volatility and very different painful periods.
- Correlation describes co-movement in this sample. It is not a causal claim and it can change in a crisis.
- A ratio is only as good as its inputs. Read the risk-free rate and frequency assumption before comparing this table with another report.

## 9. What could change the conclusion

- A different sample window or frequency. Short windows make annualized returns and Sharpe ratios unstable.
- A different risk-free rate. This matters most when returns are low or the sample is short.
- Dividends, fees, taxes, or survivorship. If prices are not total-return series, the ranking can change.
- A data error such as an unadjusted split, a missing period, or a duplicated date.
- A structural change in the assets or the market. Past co-movement is not a guarantee.

## 10. Your turn

1. Which asset had the best risk-adjusted result, and what would you check before believing it?
2. What is the difference between the CAGR and the arithmetic annualized return in this table?
3. Drop the best and worst period. Does the ranking change? Use the cleaned data to test it.
4. What would you ask for before making a decision with real money?

---

*Generated by FE Studio. The report is reproducible from the saved cleaned data, assumptions, and figures.*
