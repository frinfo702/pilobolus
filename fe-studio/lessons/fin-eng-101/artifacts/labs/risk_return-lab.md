# FE Studio lab: Risk and return

**Mode:** guided project  
**Level:** bachelor  
**Suggested session:** 45 minute sprint: complete the core steps and write the short memo  
**Roles this resembles:** performance analyst, risk analyst, asset-management analyst

> Measure what an investment actually delivered and how bumpy the ride was.

**Your focus:** 金融工学が初めての学部生向け。最初の一歩として、手書きノート付き入門スライド（時間価値・リスク・分散・CAPM・債券・オプション）を終えた直後に取り組む。合成データを使い、用語を自分の言葉で説明できることを重視する。

## 1. Why this matters

You are a junior analyst on a small endowment team. The investment committee asks whether the three funds in the attached sample earned their risk. Your job is not to pick a winner from one year of data. Your job is to describe what happened, how noisy the evidence is, and which question the committee should ask next.

## 2. Learning goals

- Convert prices into returns correctly and state the return frequency.
- Separate average return, compounded return, volatility, and drawdown.
- Interpret Sharpe and Sortino ratios without treating them as predictions.
- Write a short memo that distinguishes evidence from opinion.

## 3. The minimum theory

| Idea | Formula or rule | What it means |
| --- | --- | --- |
| Simple return | r_t = P_t / P_(t-1) - 1 | The percentage change in price from one period to the next. |
| Annualized arithmetic return | mean(r) x periods_per_year | A convenient scaling of the average period return. It is not the return you actually compounded. |
| Annualized volatility | std(r) x sqrt(periods_per_year) | A measure of how much returns moved around. It treats upside and downside movement alike. |
| Sharpe ratio | (annualized_return - risk_free_rate) / annualized_volatility | Return earned per unit of total risk. It uses arithmetic annualized return in this lab. |
| Maximum drawdown | min(W_t / max(W_s, s <= t) - 1) | The worst peak-to-trough fall in the value of the strategy. A larger positive number means a deeper fall. |
| Historical VaR (95%) | negative 5th percentile of period returns | A one-period loss threshold that was exceeded in roughly 5% of the sample. It is a historical summary, not a guarantee. |

For each formula, write down what each symbol means and its unit before using it.

## 4. Workflow

Core steps: 5 of 6. Stretch steps are marked. If you are short on time, do the core steps and still write the memo.

### 1. Frame the decision

- Write the question in one sentence. Example: "Over this sample, did the funds compensate us for their volatility?"
- Name the decision the memo should support. Example: "Keep, watch, or request more information."
- State the sample window and the currency before looking at any result.

### 2. Inspect the data before calculating

- Open the input file and check the column meanings, units, date format, and whether prices are adjusted for dividends or splits.
- Use `fe_analyze_returns` to run the checks. Do not impute missing prices silently. Read the warnings in the report.
- If the file contains returns rather than prices, tell the tool. Do not run a price calculation on a return column.

### 3. Compute and compare

- Run the analysis with an explicit risk-free rate and frequency. Write both assumptions in your notes.
- Before reading the table, estimate which asset you expect to have the highest volatility and why.
- Compare total return, compounded annual return, volatility, maximum drawdown, and Sharpe on the same sample window.

### 4. Read the figures

- In the growth chart, distinguish the ending wealth from the path. A chart can make a small difference look dramatic if the y-axis is truncated.
- In the drawdown chart, identify when the worst fall happened and whether it recovered.
- In the correlation heatmap, look for pairs that move together. Correlation is about direction and timing, not causation.

### 5. Stress the conclusion (stretch)

- Change the risk-free rate by 1 to 2 percentage points. Does the ranking of Sharpe ratios change?
- Drop the best and worst period. Is the conclusion still supported?
- Shorten the sample window. Does the ranking survive? If not, your conclusion is fragile.

### 6. Write the decision memo

- Use the five-part structure: question, data and assumptions, method, findings, implications and limits.
- Lead with the answer in two sentences. Put the support after it.
- Add one sentence a non-quant committee member can repeat without jargon.

## 5. Checks before you trust a number

- Return frequency matches the data spacing and is stated in the memo.
- The risk-free rate is annual and stated as a decimal. It is not silently set to zero for Sharpe.
- The sample window is the same for every asset and the benchmark.
- Prices are positive and dates are unique before returns are calculated.
- A return of -100% or worse is treated as a data problem, not a normal observation.
- Annualized return and compounded return are labelled separately.
- VaR is described as a sample-based estimate, not a worst-case loss.

## 6. Deliverable

Produce one short analyst memo that contains:

- A one-page memo with a clear question and decision.
- A data-check summary and a short assumptions table.
- A table of annualized return, volatility, Sharpe, maximum drawdown, and one-period VaR for each asset.
- At least one chart, with a caption that explains what the reader should notice.
- A limitations paragraph and one follow-up question for the committee.

Use the structure: **Question -> Data and assumptions -> Method -> Findings -> Implications and limits**. Put the answer in the first two sentences.

## 7. Self-check rubric

| Criterion | A strong answer | A common miss |
| --- | --- | --- |
| Correct calculation | Returns, annualization, and Sharpe use consistent periods and explicitly stated assumptions. | Mixing daily and annual inputs, or using prices as returns. |
| Evidence, not story | Claims match the table and figures, including the uncertainty from a short sample. | Calling the highest-return fund "best" without considering risk or sample length. |
| Data discipline | The memo states source, window, cleaning choices, and missing data. | Silently filling gaps, hiding the sample period, or using future information. |
| Communication | The answer comes first, jargon is defined, and one chart supports the main point. | A wall of metrics with no decision or no plain-language takeaway. |

Score yourself honestly: 0 (missing), 1 (partly there), 2 (strong). Ask the agent to challenge any score of 2.

## 8. Common beginner mistakes to check

- Using price levels instead of returns. A chart of prices mostly shows the starting price.
- Annualizing by 252 when the data are monthly, or by 12 when they are weekly.
- Treating Sharpe as forward-looking. A high past Sharpe can be luck, leverage, or a convenient sample window.
- Forgetting that volatility penalizes upside and downside equally.
- Comparing funds with different cash-flow timing or fees without adjusting for them.
- Ignoring survivorship bias when the dataset contains only funds that still exist.
- Reading correlation as causation. Two assets can move together because of a common factor.
- Reporting VaR without the sample period, confidence level, and holding period.

## 9. Industry habits to practise

- State the question and the decision before the numbers.
- Write down the data source, pull date, sample window, and currency once, then reuse it.
- Keep a reproducible artifact: raw input, cleaned data, assumptions, and output.
- Separate observed facts from forecasts or judgement.
- Present uncertainty in plain language. "The sample is short" is a finding, not an excuse.

## 10. Interview connection

Be ready to explain your choices in 60 to 90 seconds. Answer one of these aloud after you finish the memo:

- **Why can a high Sharpe ratio still be a bad investment?** Think about: Risk, leverage, sample selection, non-normal returns, fees, and capacity.
- **A fund has a higher return than its benchmark but a lower Sharpe. What happened?** Think about: Return may come from more risk. Compare volatility and drawdown.

## 11. Finish line

Before you call the lab done, answer these in your own words:

1. What is the one number you would show a decision-maker first, and why?
2. What assumption would change your conclusion the most?
3. What would you check before reusing this analysis on new data?
4. What is one thing in your memo that is a judgement rather than a fact?

---

*This is an educational lab, not investment, legal, or tax advice. Historical results do not predict future returns.*
