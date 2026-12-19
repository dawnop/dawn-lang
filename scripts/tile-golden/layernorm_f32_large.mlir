cuda_tile.module @m {
  entry @layernorm_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<ptr<f32>>, %arg2: tile<ptr<f32>>, %arg3: tile<f32>, %arg4: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 5> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: 0.0> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6 = constant <f32: 0.0> : tile<f32>
    %7, %8, %9 = for %10 in (%1 to %2, step %3) : tile<i32> iter_values(%11 = %4, %12 = %5, %13 = %6) -> (tile<f32>, tile<f32>, tile<f32>) {
      %14 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %15 = make_tensor_view %14, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
      %16 = make_partition_view %15 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
      %17, %18, %19 = get_tile_block_id : tile<i32>
      %20, %21 = load_view_tko weak %16[%17, %10] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %22 = constant <i32: 1024> : tile<i32>
      %23 = muli %10, %22 : tile<i32>
      %24 = constant <i32: 5120> : tile<i32>
      %25 = subi %24, %23 : tile<i32>
      %26 = constant <i32: 1024> : tile<i32>
      %27 = mini %26, %25 signed : tile<i32>
      %28 = itof %27 signed rounding<nearest_even> : tile<i32> -> tile<f32>
      %29 = reshape %20 : tile<1x1024xf32> -> tile<1024xf32>
      %30 = reduce %29 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%31: tile<f32>, %32: tile<f32>) {
        %33 = addf %31, %32 rounding<nearest_even> : tile<f32>
        yield %33 : tile<f32>
      }
      %34 = divf %30, %28 rounding<nearest_even> : tile<f32>
      %35 = reshape %34 : tile<f32> -> tile<1x1xf32>
      %36 = broadcast %35 : tile<1x1xf32> -> tile<1x1024xf32>
      %37 = subf %20, %36 rounding<nearest_even> : tile<1x1024xf32>
      %38 = constant <i32: 1024> : tile<i32>
      %39 = muli %10, %38 : tile<i32>
      %40 = reshape %39 : tile<i32> -> tile<1x1xi32>
      %41 = broadcast %40 : tile<1x1xi32> -> tile<1x1024xi32>
      %42 = iota : tile<1xi32>
      %43 = reshape %42 : tile<1xi32> -> tile<1x1xi32>
      %44 = broadcast %43 : tile<1x1xi32> -> tile<1x1024xi32>
      %45 = constant <i32: 0> : tile<1x1024xi32>
      %46 = muli %44, %45 : tile<1x1024xi32>
      %47 = addi %41, %46 : tile<1x1024xi32>
      %48 = iota : tile<1024xi32>
      %49 = reshape %48 : tile<1024xi32> -> tile<1x1024xi32>
      %50 = addi %47, %49 : tile<1x1024xi32>
      %51 = constant <i32: 5120> : tile<1x1024xi32>
      %52 = cmpi less_than %50, %51, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %53 = constant <f32: 0.0> : tile<1x1024xf32>
      %54 = select %52, %37, %53 : tile<1x1024xi1>, tile<1x1024xf32>
      %55 = mulf %54, %54 rounding<nearest_even> : tile<1x1024xf32>
      %56 = reshape %55 : tile<1x1024xf32> -> tile<1024xf32>
      %57 = reduce %56 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%58: tile<f32>, %59: tile<f32>) {
        %60 = addf %58, %59 rounding<nearest_even> : tile<f32>
        yield %60 : tile<f32>
      }
      %61 = addf %11, %28 rounding<nearest_even> : tile<f32>
      %62 = subf %34, %12 rounding<nearest_even> : tile<f32>
      %63 = constant <f32: 0.0> : tile<f32>
      %64 = cmpf greater_than ordered %11, %63 : tile<f32> -> tile<i1>
      %65 = divf %28, %61 rounding<nearest_even> : tile<f32>
      %66 = mulf %62, %65 rounding<nearest_even> : tile<f32>
      %67 = addf %12, %66 rounding<nearest_even> : tile<f32>
      %68 = select %64, %67, %34 : tile<i1>, tile<f32>
      %69 = constant <f32: 0.0> : tile<f32>
      %70 = cmpf greater_than ordered %11, %69 : tile<f32> -> tile<i1>
      %71 = addf %13, %57 rounding<nearest_even> : tile<f32>
      %72 = mulf %62, %62 rounding<nearest_even> : tile<f32>
      %73 = mulf %11, %28 rounding<nearest_even> : tile<f32>
      %74 = divf %73, %61 rounding<nearest_even> : tile<f32>
      %75 = mulf %72, %74 rounding<nearest_even> : tile<f32>
      %76 = addf %71, %75 rounding<nearest_even> : tile<f32>
      %77 = select %70, %76, %57 : tile<i1>, tile<f32>
      continue %61, %68, %77 : tile<f32>, tile<f32>, tile<f32>
    }
    %78 = constant <f32: 5120.0> : tile<f32>
    %79 = divf %9, %78 rounding<nearest_even> : tile<f32>
    %80 = addf %79, %arg3 rounding<nearest_even> : tile<f32>
    %81 = sqrt %80 rounding<nearest_even> : tile<f32>
    %82 = constant <i32: 0> : tile<i32>
    %83 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %84 = make_tensor_view %83, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %85 = make_partition_view %84 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %86, %87, %88 = get_tile_block_id : tile<i32>
    %89, %90 = load_view_tko weak %85[%86, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %91 = constant <i32: 0> : tile<i32>
    %92 = reshape %8 : tile<f32> -> tile<1x1xf32>
    %93 = broadcast %92 : tile<1x1xf32> -> tile<1x1024xf32>
    %94 = subf %89, %93 rounding<nearest_even> : tile<1x1024xf32>
    %95 = reshape %81 : tile<f32> -> tile<1x1xf32>
    %96 = broadcast %95 : tile<1x1xf32> -> tile<1x1024xf32>
    %97 = divf %94, %96 rounding<nearest_even> : tile<1x1024xf32>
    %98 = assume div_by<16>, %arg1 : tile<ptr<f32>>
    %99 = make_tensor_view %98, shape = [1, 5120], strides = [5120, 1] : tensor_view<1x5120xf32, strides=[5120, 1]>
    %100 = make_partition_view %99 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %101, %102 = load_view_tko weak %100[%91, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %103 = mulf %97, %101 rounding<nearest_even> : tile<1x1024xf32>
    %104 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %105 = make_tensor_view %104, shape = [1, 5120], strides = [5120, 1] : tensor_view<1x5120xf32, strides=[5120, 1]>
    %106 = make_partition_view %105 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %107, %108 = load_view_tko weak %106[%91, %82] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %109 = addf %103, %107 rounding<nearest_even> : tile<1x1024xf32>
    %110 = assume div_by<16>, %arg4 : tile<ptr<f32>>
    %111 = make_tensor_view %110, shape = [4, 5120], strides = [5120, 1] : tensor_view<4x5120xf32, strides=[5120, 1]>
    %112 = make_partition_view %111 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>
    %113, %114, %115 = get_tile_block_id : tile<i32>
    %116 = constant <i32: 8> : tile<i32>
    %117 = muli %114, %116 : tile<i32>
    %118 = store_view_tko weak %109, %112[%86, %117] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %119 = constant <i32: 1> : tile<i32>
    %120, %121 = load_view_tko weak %85[%86, %119] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %122 = constant <i32: 0> : tile<i32>
    %123 = subf %120, %93 rounding<nearest_even> : tile<1x1024xf32>
    %124 = divf %123, %96 rounding<nearest_even> : tile<1x1024xf32>
    %125, %126 = load_view_tko weak %100[%122, %119] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %127 = mulf %124, %125 rounding<nearest_even> : tile<1x1024xf32>
    %128, %129 = load_view_tko weak %106[%122, %119] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %130 = addf %127, %128 rounding<nearest_even> : tile<1x1024xf32>
    %131 = constant <i32: 8> : tile<i32>
    %132 = muli %114, %131 : tile<i32>
    %133 = constant <i32: 1> : tile<i32>
    %134 = addi %132, %133 : tile<i32>
    %135 = store_view_tko weak %130, %112[%86, %134] token=%118 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %136 = constant <i32: 2> : tile<i32>
    %137, %138 = load_view_tko weak %85[%86, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %139 = constant <i32: 0> : tile<i32>
    %140 = subf %137, %93 rounding<nearest_even> : tile<1x1024xf32>
    %141 = divf %140, %96 rounding<nearest_even> : tile<1x1024xf32>
    %142, %143 = load_view_tko weak %100[%139, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %144 = mulf %141, %142 rounding<nearest_even> : tile<1x1024xf32>
    %145, %146 = load_view_tko weak %106[%139, %136] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %147 = addf %144, %145 rounding<nearest_even> : tile<1x1024xf32>
    %148 = constant <i32: 8> : tile<i32>
    %149 = muli %114, %148 : tile<i32>
    %150 = constant <i32: 2> : tile<i32>
    %151 = addi %149, %150 : tile<i32>
    %152 = store_view_tko weak %147, %112[%86, %151] token=%135 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %153 = constant <i32: 3> : tile<i32>
    %154, %155 = load_view_tko weak %85[%86, %153] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %156 = constant <i32: 0> : tile<i32>
    %157 = subf %154, %93 rounding<nearest_even> : tile<1x1024xf32>
    %158 = divf %157, %96 rounding<nearest_even> : tile<1x1024xf32>
    %159, %160 = load_view_tko weak %100[%156, %153] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %161 = mulf %158, %159 rounding<nearest_even> : tile<1x1024xf32>
    %162, %163 = load_view_tko weak %106[%156, %153] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %164 = addf %161, %162 rounding<nearest_even> : tile<1x1024xf32>
    %165 = constant <i32: 8> : tile<i32>
    %166 = muli %114, %165 : tile<i32>
    %167 = constant <i32: 3> : tile<i32>
    %168 = addi %166, %167 : tile<i32>
    %169 = store_view_tko weak %164, %112[%86, %168] token=%152 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %170 = constant <i32: 4> : tile<i32>
    %171, %172 = load_view_tko weak %85[%86, %170] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %173 = constant <i32: 0> : tile<i32>
    %174 = subf %171, %93 rounding<nearest_even> : tile<1x1024xf32>
    %175 = divf %174, %96 rounding<nearest_even> : tile<1x1024xf32>
    %176, %177 = load_view_tko weak %100[%173, %170] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %178 = mulf %175, %176 rounding<nearest_even> : tile<1x1024xf32>
    %179, %180 = load_view_tko weak %106[%173, %170] token=%0 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<1x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %181 = addf %178, %179 rounding<nearest_even> : tile<1x1024xf32>
    %182 = constant <i32: 8> : tile<i32>
    %183 = muli %114, %182 : tile<i32>
    %184 = constant <i32: 4> : tile<i32>
    %185 = addi %183, %184 : tile<i32>
    %186 = store_view_tko weak %181, %112[%86, %185] token=%169 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x5120xf32, strides=[5120, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
