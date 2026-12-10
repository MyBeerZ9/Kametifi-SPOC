import random
import statistics

def run_monte_carlo(runs=10000, seed=42):
    random.seed(seed)
    sr_tvl = 50_000.0
    jr_tvl = 18_000.0
    reserve = 10_000.0
    cds_pool = 1_000.0
    fx_buffer = 1_500.0

    sr_losses = []
    jr_losses = []

    for _ in range(runs):
        # Simulate 5 borrowers drawing up to 35% per-source cap & 85% max utilization
        max_pool_debt = 0.85 * (sr_tvl + jr_tvl)
        debt = random.uniform(8_000.0, max_pool_debt * 0.65)
        reliability = random.uniform(0.65, 0.96)
        c_i = max(0.20, 0.20 + 0.70 * (1.0 - reliability) / 0.50)
        collateral = debt * c_i

        # Correlated regional/macro shock: 4% chance of severe 2.2x loss event + 3.5% FX shock
        macro_shock = random.random() < 0.04
        default_prob = 0.14 if macro_shock else 0.025
        if random.random() >= default_prob:
            sr_losses.append(0.0)
            jr_losses.append(0.0)
            continue

        loss = debt * (random.uniform(0.65, 1.0) if macro_shock else random.uniform(0.35, 0.85))
        if macro_shock:
            # FX shock covered by fx_buffer first
            fx_gap = loss * 0.035
            fx_covered = min(fx_gap, fx_buffer)
            loss = max(0.0, loss - fx_covered)

        # 5-Tier Waterfall: 1. Collateral -> 2. Micro-CDS -> 3. Reserve -> 4. Junior -> 5. Senior
        loss = max(0.0, loss - collateral)
        loss = max(0.0, loss - cds_pool)
        loss = max(0.0, loss - reserve)
        jr_hit = min(loss, jr_tvl)
        loss -= jr_hit
        sr_hit = min(loss, sr_tvl)

        jr_losses.append(jr_hit)
        sr_losses.append(sr_hit)

    zero_sr_pct = sum(1 for x in sr_losses if x == 0.0) / runs * 100.0
    mean_jr = statistics.mean(jr_losses)
    max_sr = max(sr_losses)
    print(f"Monte Carlo ({runs} runs): Senior $0-loss rate = {zero_sr_pct:.2f}%, Max Senior Loss = ${max_sr:.2f}, Mean Junior Loss = ${mean_jr:.2f}")

if __name__ == "__main__":
    run_monte_carlo()
