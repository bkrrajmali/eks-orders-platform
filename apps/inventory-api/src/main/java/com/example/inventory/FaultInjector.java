package com.example.inventory;

import io.opentelemetry.instrumentation.annotations.WithSpan;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Component;
import org.springframework.web.server.ResponseStatusException;

import java.util.concurrent.ThreadLocalRandom;

/**
 * Lets you break the service on purpose to exercise the observability stack:
 *   FAULT_ERROR_RATE   fraction of requests that return 503  -> 5xx ratio alerts
 *   FAULT_LATENCY_MS   sleep per request                      -> p95 alerts + slow span in X-Ray
 *   FAULT_CPU_BURN_MS  busy-loop per request                  -> CPU throttling in Grafana
 * Each fault runs inside its own named span, so X-Ray shows exactly which
 * operation consumed the time.
 */
@Component
public class FaultInjector {

    private final double errorRate;
    private final long latencyMs;
    private final long cpuBurnMs;

    public FaultInjector(@Value("${fault.error-rate:0}") double errorRate,
                         @Value("${fault.latency-ms:0}") long latencyMs,
                         @Value("${fault.cpu-burn-ms:0}") long cpuBurnMs) {
        this.errorRate = errorRate;
        this.latencyMs = latencyMs;
        this.cpuBurnMs = cpuBurnMs;
    }

    public void maybeInject() {
        if (latencyMs > 0) {
            slowDependencyCall();
        }
        if (cpuBurnMs > 0) {
            cpuIntensiveWork();
        }
        if (errorRate > 0 && ThreadLocalRandom.current().nextDouble() < errorRate) {
            throw new ResponseStatusException(HttpStatus.SERVICE_UNAVAILABLE, "injected fault");
        }
    }

    /** Simulates a slow downstream (e.g. a database). Shows up as its own span. */
    @WithSpan("inventory.slow_dependency_call")
    void slowDependencyCall() {
        try {
            Thread.sleep(latencyMs);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /** Burns CPU so the container hits its CPU limit and gets throttled. */
    @WithSpan("inventory.cpu_intensive_work")
    void cpuIntensiveWork() {
        long end = System.nanoTime() + cpuBurnMs * 1_000_000;
        double x = 0;
        while (System.nanoTime() < end) {
            x += Math.sqrt(x + 1);
        }
        if (x < 0) {
            throw new IllegalStateException(); // keeps the JIT from removing the loop
        }
    }
}
