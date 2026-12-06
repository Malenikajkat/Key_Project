# Финальный образ на scratch: бинарник Go со статической линковкой,
# итоговый размер < 1 МБ (требование задания — < 300 МБ).
FROM scratch
COPY go-service-bin /app/go-service
USER 10001
EXPOSE 8080
ENTRYPOINT ["/app/go-service"]
