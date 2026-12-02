package com.example.inventory;

import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;

import java.util.Collection;
import java.util.Map;

@RestController
@RequestMapping("/inventory")
public class InventoryController {

    public record ReserveRequest(@Min(1) @Max(100) int quantity) {}

    private static final Logger log = LoggerFactory.getLogger(InventoryController.class);

    private final InventoryService service;
    private final FaultInjector faults;

    public InventoryController(InventoryService service, FaultInjector faults) {
        this.service = service;
        this.faults = faults;
    }

    @GetMapping
    public Collection<InventoryService.Item> list() {
        faults.maybeInject();
        return service.all();
    }

    @GetMapping("/{sku}")
    public ResponseEntity<InventoryService.Item> get(@PathVariable String sku) {
        faults.maybeInject();
        return ResponseEntity.of(service.find(sku));
    }

    @PostMapping("/{sku}/reserve")
    public ResponseEntity<Map<String, Object>> reserve(@PathVariable String sku,
                                                       @Valid @RequestBody ReserveRequest request) {
        faults.maybeInject();
        InventoryService.Reservation r = service.reserve(sku, request.quantity());
        return switch (r.outcome()) {
            case RESERVED -> {
                log.info("reserved {} x {} (remaining {})", request.quantity(), sku, r.remaining());
                yield ResponseEntity.ok(Map.<String, Object>of("sku", sku, "reserved", request.quantity(), "remaining", r.remaining()));
            }
            case OUT_OF_STOCK -> {
                log.warn("out of stock: wanted {} x {}, have {}", request.quantity(), sku, r.remaining());
                yield ResponseEntity.status(HttpStatus.CONFLICT)
                        .body(Map.<String, Object>of("error", "insufficient stock", "available", r.remaining()));
            }
            case UNKNOWN_SKU -> {
                log.info("unknown sku {}", sku);
                yield ResponseEntity.status(HttpStatus.NOT_FOUND).body(Map.<String, Object>of("error", "unknown sku"));
            }
        };
    }
}
