package com.example.inventory;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import org.slf4j.MDC;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

import java.io.IOException;

/**
 * Puts the X-Ray-format trace ID ("1-xxxxxxxx-yyyy...") into the logging MDC, so
 * every JSON log line for a request carries the same ID you see in the X-Ray console.
 * (The OpenTelemetry agent also adds the W3C-format "trace_id" itself.)
 */
@Component
public class TraceIdLoggingFilter extends OncePerRequestFilter {

    static final String KEY = "xray_trace_id";

    @Override
    protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
            throws ServletException, IOException {
        SpanContext ctx = Span.current().getSpanContext();
        if (ctx.isValid()) {
            String id = ctx.getTraceId();
            MDC.put(KEY, "1-" + id.substring(0, 8) + "-" + id.substring(8));
        }
        try {
            chain.doFilter(request, response);
        } finally {
            MDC.remove(KEY);
        }
    }
}
