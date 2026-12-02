package com.example.inventory;

import io.micrometer.core.instrument.MeterRegistry;
import io.opentelemetry.instrumentation.annotations.SpanAttribute;
import io.opentelemetry.instrumentation.annotations.WithSpan;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Service;

import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;

/** In-memory stock store. Restocks on a timer so synthetic traffic never drains it for good. */
@Service
public class InventoryService {

    public record Item(String sku, String name, int available) {}

    public enum Outcome { RESERVED, OUT_OF_STOCK, UNKNOWN_SKU }

    public record Reservation(Outcome outcome, int remaining) {}

    private static final Logger log = LoggerFactory.getLogger(InventoryService.class);

    private static final List<Item> SEED = List.of(
            new Item("SKU-1001", "Mechanical keyboard", 500),
            new Item("SKU-1002", "USB-C hub", 300),
            new Item("SKU-1003", "27in monitor", 200),
            new Item("SKU-1004", "Wireless mouse", 100),
            new Item("SKU-1005", "Laptop stand", 25));

    private final Map<String, Item> stock = new LinkedHashMap<>();
    private final MeterRegistry meters;
    private final int restockThreshold;

    public InventoryService(MeterRegistry meters,
                            @Value("${inventory.restock-threshold:20}") int restockThreshold) {
        this.meters = meters;
        this.restockThreshold = restockThreshold;
        SEED.forEach(i -> stock.put(i.sku(), i));
    }

    public synchronized Collection<Item> all() {
        return List.copyOf(stock.values());
    }

    public synchronized Optional<Item> find(String sku) {
        return Optional.ofNullable(stock.get(sku));
    }

    @WithSpan("inventory.reserve_stock")
    public synchronized Reservation reserve(@SpanAttribute("inventory.sku") String sku,
                                           @SpanAttribute("inventory.quantity") int quantity) {
        Item item = stock.get(sku);
        Reservation result;
        if (item == null) {
            result = new Reservation(Outcome.UNKNOWN_SKU, 0);
        } else if (item.available() < quantity) {
            result = new Reservation(Outcome.OUT_OF_STOCK, item.available());
        } else {
            Item updated = new Item(sku, item.name(), item.available() - quantity);
            stock.put(sku, updated);
            result = new Reservation(Outcome.RESERVED, updated.available());
        }
        meters.counter("inventory.reservations", "result", result.outcome().name().toLowerCase()).increment();
        return result;
    }

    @Scheduled(fixedRateString = "${inventory.restock-interval-ms:30000}")
    public synchronized void restock() {
        for (Item seed : SEED) {
            Item current = stock.get(seed.sku());
            if (current.available() < restockThreshold) {
                stock.put(seed.sku(), seed);
                meters.counter("inventory.restocks", "sku", seed.sku()).increment();
                log.info("restocked {} from {} to {}", seed.sku(), current.available(), seed.available());
            }
        }
    }
}
