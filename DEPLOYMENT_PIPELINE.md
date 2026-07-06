# Deployment Pipeline

## Objetivo

Este pipeline automatiza el despliegue del sistema Delivery en la instancia
EC2 existente. La implementación corresponde a la topología real del proyecto:

```text
Desarrollador
    ↓
git push a main
    ↓
GitHub
    ↓
GitHub Actions
    ↓
SSH
    ↓
AWS EC2
    ↓
docker compose
    ↓
Aplicación actualizada
```

El backend contiene la definición reutilizable del pipeline. El frontend la
invoca desde su propio repositorio, por lo que un cambio en cualquiera de los
dos `main` actualiza el stack completo sin duplicar la lógica de CI/CD.

## Arquitectura desplegada

La instancia usa esta estructura:

```text
/home/ubuntu/delivery-deploy/
├── delivery_backend/
│   ├── .env
│   ├── docker-compose.aws.yml
│   └── deploy/nginx/default.conf
└── delivery_frontend/
```

`docker-compose.aws.yml` crea una red privada y cinco servicios:

| Servicio | Imagen | Exposición | Persistencia |
| --- | --- | --- | --- |
| `db` | `postgis/postgis:16-3.4` | Solo red Compose, puerto 5432 | `delivery_postgres_data` |
| `backend` | Build local `delivery-backend:aws` | Solo red Compose, puerto 8080 | `delivery_uploads` |
| `frontend` | Build del repositorio hermano | Solo red Compose, puerto 80 | Imagen inmutable |
| `nginx` | `nginx:1.27-alpine` | Puertos 80 y 443 | Certificados y challenge ACME |
| `certbot` | `certbot/certbot:latest` | Solo red Compose | Certificados y challenge ACME |

Nginx publica el frontend, `/api`, `/uploads`, Swagger y OpenAPI. PostgreSQL y
Spring Boot no se exponen directamente a Internet. Flyway aplica las
migraciones cuando arranca el backend.

## Workflows

### Backend

Archivo: `.github/workflows/deploy-ec2.yml`

Se ejecuta con:

- `push` a `main`;
- `workflow_dispatch` para una ejecución manual controlada;
- `workflow_call` desde el repositorio frontend.

El job `Validate and build`:

1. obtiene backend y frontend;
2. ejecuta `./mvnw verify`;
3. ejecuta `npm ci` y el build de TypeScript/Vite;
4. valida `docker-compose.aws.yml`;
5. construye las dos imágenes de producción.

Solo si todas las validaciones terminan correctamente se ejecuta `Deploy
through SSH`.

### Frontend

El archivo `.github/workflows/deploy-ec2.yml` de `delivery_frontend` invoca el
workflow reutilizable del backend. De esta forma un `push` a su `main` valida
ambos componentes y despliega la revisión exacta del frontend que originó la
ejecución.

## Actualización en EC2

GitHub Actions abre una conexión SSH y carga `deploy/deploy-ec2.sh` directamente
desde `origin/main`. El script:

1. adquiere un bloqueo con `flock` para impedir despliegues concurrentes;
2. comprueba repositorios, rama `main`, `.env`, Docker y Compose;
3. permite únicamente la adaptación local conocida de
   `deploy/nginx/default.conf`;
4. actualiza ambos repositorios exclusivamente con fast-forward;
5. compara cada commit con el último despliegue exitoso;
6. valida Compose y construye solo las imágenes afectadas;
7. aplica cambios con `docker compose up -d`, que conserva los contenedores
   cuya configuración no cambió;
8. recarga Nginx si cambió backend, frontend o su configuración;
9. espera que base de datos y backend estén saludables;
10. comprueba los cinco contenedores y consulta OpenAPI por HTTPS;
11. guarda los SHA desplegados únicamente después de superar todas las pruebas.

La detección de cambios sigue esta matriz:

| Cambio | Acción |
| --- | --- |
| Java, Maven, migraciones, configuración Spring o Dockerfile backend | Build y reemplazo de `backend` |
| React, TypeScript, npm, Vite, Nginx interno o Dockerfile frontend | Build y reemplazo de `frontend` |
| `docker-compose.aws.yml` | Build de imágenes locales, pull de imágenes externas y aplicación de Compose |
| `deploy/nginx/default.conf` | Validación y recarga de Nginx |
| Documentación o workflow | Sin rebuild; se verifica que todo continúe activo |

Antes de reemplazar contenedores se completan todas las compilaciones. Si algo
falla, el workflow se detiene, muestra `docker compose ps` y los últimos logs.
El estado de despliegue exitoso no avanza, de modo que el siguiente intento
vuelve a procesar los cambios pendientes.

## GitHub Secrets

Configurar los mismos Secrets en `delivery_backend` y `delivery_frontend`:

| Secret | Valor |
| --- | --- |
| `EC2_HOST` | IP o DNS público de la instancia, actualmente `34.204.108.13` |
| `EC2_USER` | Usuario SSH, actualmente `ubuntu` |
| `EC2_SSH_KEY` | Contenido completo de la llave privada PEM autorizada en EC2 |
| `EC2_KNOWN_HOSTS` | Línea(s) `known_hosts` verificadas para la instancia |

Para obtener el contenido de la llave:

```bash
cat ~/Downloads/Delivery.pem
```

Copiar la salida al Secret `EC2_SSH_KEY`; nunca copiar el archivo al
repositorio.

Para preparar `EC2_KNOWN_HOSTS`, verificar primero la huella mostrada por AWS o
por una conexión SSH previamente confiable. Después obtener la entrada local:

```bash
ssh-keygen -F 34.204.108.13 -f ~/.ssh/known_hosts
```

Copiar las líneas de clave (no las líneas de comentario) al Secret. El pipeline
usa `StrictHostKeyChecking=yes`; una clave distinta detiene el despliegue.

Se recomienda crear en ambos repositorios un Environment llamado `production`.
Puede añadirse aprobación obligatoria si se necesita control manual antes del
job de despliegue.

## Preparación única de EC2

El pipeline presupone el despliegue ya creado según
`DEPLOYMENT_SETUP_GUIDE.md`:

- Docker Engine y el plugin Compose instalados;
- usuario SSH con acceso a Docker mediante `sudo` sin contraseña;
- repositorios ubicados en `~/delivery-deploy`;
- ambos repositorios en `main`;
- `.env` de producción en `delivery_backend`;
- certificado TLS emitido y puertos 22, 80 y 443 habilitados.

Los repositorios deben permanecer sin cambios locales, excepto la sustitución
del dominio/IP en `deploy/nginx/default.conf`. Cualquier otra diferencia detiene
el pipeline para no sobrescribir trabajo del servidor.

## Despliegue manual de emergencia

Conectarse a EC2:

```bash
ssh -i ~/Downloads/Delivery.pem ubuntu@34.204.108.13
```

Actualizar ambos repositorios y ejecutar el mismo script usado por Actions:

```bash
cd ~/delivery-deploy/delivery_backend
git fetch origin main
git merge --ff-only origin/main

cd ~/delivery-deploy/delivery_frontend
git fetch origin main
git merge --ff-only origin/main

bash ~/delivery-deploy/delivery_backend/deploy/deploy-ec2.sh \
  ~/delivery-deploy
```

Si se requiere el procedimiento manual anterior:

```bash
cd ~/delivery-deploy/delivery_backend
sudo docker compose -f docker-compose.aws.yml --env-file .env \
  up -d --build backend frontend
sudo docker compose -f docker-compose.aws.yml --env-file .env \
  exec nginx nginx -s reload
```

No ejecutar `docker compose down -v`: elimina la base de datos, las imágenes
cargadas y los certificados persistentes.

## Verificación

En GitHub Actions deben finalizar correctamente los jobs `Validate and build` y
`Deploy through SSH`. En EC2:

```bash
cd ~/delivery-deploy/delivery_backend
sudo docker compose -f docker-compose.aws.yml --env-file .env ps
curl -I https://34.204.108.13.sslip.io/
curl -I https://34.204.108.13.sslip.io/v3/api-docs
```

El resultado esperado es:

- `db` y `backend` en estado `healthy`;
- `frontend`, `nginx` y `certbot` en estado `running`;
- página principal y OpenAPI respondiendo por HTTPS.
