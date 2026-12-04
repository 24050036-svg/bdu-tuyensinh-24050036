FROM nginx:1.27-alpine

COPY nginx.conf /etc/nginx/backend.conf.template
COPY backend-url.sh /docker-entrypoint.d/15-backend-url.sh
RUN sed -i 's/\r$//' /docker-entrypoint.d/15-backend-url.sh && chmod +x /docker-entrypoint.d/15-backend-url.sh

ENV BACKEND_URL=http://backend:8000
COPY index.html style.css app.js /usr/share/nginx/html/

EXPOSE 80
