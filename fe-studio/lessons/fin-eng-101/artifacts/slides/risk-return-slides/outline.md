# Lecture outline: risk return slides

**Source:** `risk-return-slides.pptx`  
**Extracted:** 2026-12-31T03:30:28+00:00  
**Slides:** 9

> This is an extraction, not a summary. Slide numbers match the original deck. Check the original file when a formula or number matters.

## Slide 1 - Risk and Return

Risk and Return

From prices to decisions
FIN 301 · bachelor financial engineering lab · synthetic teaching deck

FE Studio teaching deck · synthetic data · slide 1

**Speaker notes:** Welcome. The goal is not to memorise ratios. The goal is to read a return series, challenge a comparison, and write a memo a decision-maker can use.

## Slide 2 - Why returns, not prices?

Why returns, not prices?

• A price of 100 tells you little without the starting price and the time elapsed.
• Returns put different assets on a comparable percentage basis.
• Simple return: the percentage change you actually earned in one period.
• Return frequency matters: daily, weekly, and monthly are not interchangeable.
• Before comparing two funds, check the sample window, currency, and whether prices include dividends.

FE Studio teaching deck · synthetic data · slide 2

**Speaker notes:** Ask the class why a 100-dollar stock is not automatically more expensive than a 10-dollar stock. The answer is scale. Returns remove scale but not risk.

## Slide 3 - Simple returns: the basic unit

Simple returns: the basic unit

• Formula: r_t = P_t / P_(t-1) - 1
• If a price rises from 100 to 105, the simple return is 5%.
• If it then falls to 99, the next return is -5.71%, not -5%.
• Compounding means a 5% gain and a 5% loss do not cancel out.
• Use log returns only when the question calls for them. This lab uses simple returns.

Period | Price | Simple return
Start | 100.00 | —
Week 1 | 105.00 | 5.00%
Week 2 | 99.75 | -5.00%

FE Studio teaching deck · synthetic data · slide 3

**Speaker notes:** The second return is measured from 105, so the denominator changes. That is why gains and losses are asymmetric.

## Slide 4 - Risk: volatility and drawdown

Risk: volatility and drawdown

• Volatility measures how far returns move around their average. It treats upside and downside alike.
• Annualized volatility = stdev(period returns) × square root(periods per year).
• Maximum drawdown measures the worst peak-to-trough fall in the value path.
• Two funds can have the same volatility and very different drawdowns.
• Drawdown is about the path an investor actually had to sit through.

FE Studio teaching deck · synthetic data · slide 4

**Speaker notes:** Volatility is not the same as loss. A fund can be volatile and still end higher. Drawdown tells you how painful the ride was.

## Slide 5 - Risk-adjusted performance

Risk-adjusted performance

• Sharpe ratio = (annualized return - risk-free rate) / annualized volatility.
• Sortino ratio uses downside deviation instead of total volatility.
• Report the risk-free rate, frequency, and sample window. A ratio without inputs is not reproducible.
• A high past Sharpe is a sample estimate, not a forecast. Check leverage, costs, and stability.

Measure | Question it answers | What it ignores
Sharpe | Return per unit of total risk | Upside/downside asymmetry, path
Sortino | Return per unit of downside risk | Magnitude of rare tail events
Max drawdown | Worst peak-to-trough loss | How long recovery took

FE Studio teaching deck · synthetic data · slide 5

**Speaker notes:** A ratio is a summary, not a verdict. Ask which risk measure fits the decision and whether the sample supports a stable comparison.

## Slide 6 - Same ending value, different experience

Same ending value, different experience

FE Studio teaching deck · synthetic data · slide 6

**Speaker notes:** Both funds end at 118. The bumpy fund had a much deeper interim fall. If an investor needed to sell during the dip, the ending value would not have saved them.

![Slide 6 figure: slide-06-fig-00.png](figures/slide-06-fig-00.png)

## Slide 7 - Diversification and correlation

Diversification and correlation

• Portfolio risk depends on individual volatilities and on how the assets move together.
• Correlation near +1 gives little diversification benefit.
• Correlation near 0 or below 0 can reduce portfolio volatility without lowering expected return.
• Correlations are estimated from a sample and can rise in a crisis.
• Do not confuse a low historical correlation with a guarantee of future protection.

FE Studio teaching deck · synthetic data · slide 7

**Speaker notes:** The key insight is the covariance term. Adding an asset with the same expected return and volatility can still reduce risk if its correlation is low.

## Slide 8 - CAPM and beta

CAPM and beta

• CAPM: expected excess return = beta × expected market excess return.
• Beta is the slope of asset excess returns on market excess returns.
• Alpha is the intercept. In a sample, it is an estimate, not proof of skill.
• R-squared tells you how much of the asset's movement the market explains.
• Beta depends on the market proxy, sample window, frequency, and risk-free rate.

FE Studio teaching deck · synthetic data · slide 8

**Speaker notes:** A low R-squared means the market explains little of the asset's movement, so the beta is less precise. Two analysts can defend different betas without either being dishonest.

## Slide 9 - Your assignment

Your assignment

• Use the synthetic weekly dataset with BALANCED, CORE_BOND, GROWTH, and MKT.
• Run the return and risk checks. State the frequency, risk-free rate, and sample window.
• Compare total return, volatility, drawdown, and Sharpe. Estimate one ranking before you compute it.
• Draw the risk-return map and write one paragraph on what it does and does not prove.
• Deliverable: a one-page memo with assumptions, evidence, limitations, and one follow-up question.

FE Studio teaching deck · synthetic data · slide 9

**Speaker notes:** The memo is the deliverable, not the chart. Ask students to lead with the answer and label assumptions clearly.
