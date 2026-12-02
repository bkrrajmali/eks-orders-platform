package com.example.inventory;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.autoconfigure.actuate.observability.AutoConfigureObservability;
import org.springframework.boot.test.autoconfigure.web.servlet.AutoConfigureMockMvc;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.http.MediaType;
import org.springframework.test.annotation.DirtiesContext;
import org.springframework.test.web.servlet.MockMvc;

import static org.hamcrest.Matchers.containsString;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

@SpringBootTest
@AutoConfigureMockMvc
@AutoConfigureObservability
@DirtiesContext(classMode = DirtiesContext.ClassMode.AFTER_EACH_TEST_METHOD)
class InventoryControllerTest {

    @Autowired
    MockMvc mvc;

    private org.springframework.test.web.servlet.ResultActions reserve(String sku, int qty) throws Exception {
        return mvc.perform(post("/inventory/{sku}/reserve", sku)
                .contentType(MediaType.APPLICATION_JSON)
                .content("{\"quantity\": " + qty + "}"));
    }

    @Test
    void listsSeededItems() throws Exception {
        mvc.perform(get("/inventory"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.length()").value(5));
    }

    @Test
    void reservesStock() throws Exception {
        reserve("SKU-1001", 3)
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.remaining").value(497));
    }

    @Test
    void unknownSkuIs404() throws Exception {
        reserve("NOPE", 1).andExpect(status().isNotFound());
    }

    @Test
    void insufficientStockIs409() throws Exception {
        reserve("SKU-1005", 26).andExpect(status().isConflict());
    }

    @Test
    void invalidQuantityIs400() throws Exception {
        reserve("SKU-1001", 0).andExpect(status().isBadRequest());
    }

    @Test
    void exposesPrometheusMetrics() throws Exception {
        reserve("SKU-1001", 1);
        mvc.perform(get("/actuator/prometheus"))
                .andExpect(status().isOk())
                .andExpect(content().string(containsString("inventory_reservations_total")));
    }
}
