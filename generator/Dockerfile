FROM python:3.12-slim
WORKDIR /app

# 라이브러리를 먼저 설치: 코드만 바뀌면 이 단계는 build cache(빌드 캐시)를 재사용
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py rules.py ./

# non-root user(일반 계정)로 실행
RUN useradd --no-create-home generator
USER generator

# exec form(배열 형식): python이 PID 1이 되어 docker stop의 SIGTERM을 직접 받음
CMD ["python", "app.py"]
